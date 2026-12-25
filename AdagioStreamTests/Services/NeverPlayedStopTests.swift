// NeverPlayedStopTests.swift
//
// beads_mobilemusic-j41: when VLC stops or ends a source it never decoded a
// single audio frame of (e.g. an MP4 with its moov atom at the end, served
// without Range support), syncState() must surface an error and must not
// auto-advance. Observed real sequence for that reproducer:
//   stopped → opening → buffering → esAdded → playing → ended (time 0)
//   → stopped, readBytes ≈ 2× file size, time 0, playedAudioBuffers 0
//   (decodedAudio is 0 or 1 depending on timing, so it is not the signal).
// syncState() reads mediaPlayer.state on the main actor, so it may see
// either .ended or .stopped — both are covered.
//
// Drives the real syncState() with a stubbed VLCMediaPlayer.

#if os(iOS)
import XCTest
@testable import AdagioStream
@preconcurrency import VLCKitSPM

private final class StubMedia: VLCMedia {
    var readBytes: Int32 = 0
    var playedAudioBuffers: Int32 = 0
    var stubDecodedAudio: Int32 = 1  // reproducer decodes 0 or 1 block, plays none
    // VLC 3 keeps the last stats snapshot after the input ends, so a download
    // that took over ~1 s still reports inputBitrate > 0 at .ended/.stopped.
    var stubInputBitrate: Float = 0
    override var statistics: VLCMedia.Stats {
        VLCMedia.Stats(
            readBytes: readBytes, inputBitrate: stubInputBitrate, demuxReadBytes: 0, demuxBitrate: 0,
            demuxCorrupted: 0, demuxDiscontinuity: 0, decodedVideo: 0, decodedAudio: stubDecodedAudio,
            displayedPictures: 0, lostPictures: 0, playedAudioBuffers: playedAudioBuffers, lostAudioBuffers: 0,
            sentPackets: 0, sentBytes: 0, sendBitrate: 0
        )
    }
}

private final class StubPlayer: VLCMediaPlayer {
    var stubState: VLCMediaPlayerState = .stopped
    let stubMedia = StubMedia(url: URL(string: "http://127.0.0.1:9/stub")!)
    override var state: VLCMediaPlayerState { stubState }
    var stubTimeMs: Int32 = 0
    override var isPlaying: Bool { false }
    override var time: VLCTime {
        get { VLCTime(int: stubTimeMs) }
        set { _ = newValue }
    }
    override var media: VLCMedia? {
        get { stubMedia }
        set { _ = newValue }
    }
}

@MainActor
final class NeverPlayedStopTests: XCTestCase {

    private let service = AudioPlayerService.shared
    private var originalPlayer: VLCMediaPlayer!
    private var stub: StubPlayer!
    private let neverPlayedMessage = AudioPlayerService.neverPlayedMessage

    private let lastPlayedSuiteName = "NeverPlayedStopTests"
    private var savedLastPlayedChannelID: Any?

    override func setUp() async throws {
        // Clear anything a previous test (or the app) left on the shared service.
        service.interruptedChannel = nil
        service.stop()
        service.audiobookSession = nil
        service.isRidingOutInterruption = false
        service.hasReceivedData = false
        service.wasAwaitingInitialBuffer = false
        service.error = nil
        service.releaseReconnectGuard()

        // play() (time-shift buffer ended) persists the last-played
        // channel; keep it off the simulator app's real defaults.
        savedLastPlayedChannelID = UserDefaults.standard.object(forKey: "lastPlayedChannelID")
        let suite = UserDefaults(suiteName: lastPlayedSuiteName)!
        suite.removePersistentDomain(forName: lastPlayedSuiteName)
        LastPlayedItem.defaults = suite

        originalPlayer = service.mediaPlayer
        stub = StubPlayer()
        service.mediaPlayer = stub
    }

    override func tearDown() async throws {
        // play() schedules a debounced startStream that stop() doesn't cancel.
        service.pendingPlayWorkItem?.cancel()
        service.pendingPlayWorkItem = nil
        // stop() also nils currentChannel, so a pending probe re-schedule
        // (which checks the channel id) bails.
        service.stop()
        service.releaseReconnectGuard()
        service.mediaPlayer = originalPlayer
        service.error = nil

        UserDefaults(suiteName: lastPlayedSuiteName)?.removePersistentDomain(forName: lastPlayedSuiteName)
        LastPlayedItem.defaults = .standard
        UserDefaults.standard.set(savedLastPlayedChannelID, forKey: "lastPlayedChannelID")
    }

    /// Mirrors the state startLibraryTrack() leaves behind, without starting VLC.
    private func activateLibrary(decodedSoFar: Int32) {
        let tracks = [makeTrack(id: "j41-a", title: "A"), makeTrack(id: "j41-b", title: "B")]
        service.currentChannel = nil
        service.currentTrack = tracks[0]
        service.playbackSource = .library(queue: tracks, index: 0)
        // aqz.4: queue index/API are owned by PlaybackQueue; load them the way setQueue does.
        service.applyLibraryQueueState(queueCount: tracks.count, index: 0, displayArtistName: nil,
                                       api: NavidromeAPI(host: URL(string: "http://127.0.0.1:9")!, username: "u", password: "p"))
        service.streamStartTime = Date()
        service.playerStartTime = .distantPast  // long enough to have opened
        service.lastActiveDecodedAudio = decodedSoFar
        service.isActiveSession = true
    }

    private let radioChannel = Channel(
        id: "j41-radio", name: "J41 Radio",
        streamURL: URL(string: "http://127.0.0.1:9/radio")!, group: "Test"
    )

    /// Mirrors the state startStream(for:) leaves behind, without starting VLC.
    private func activateRadio(decodedSoFar: Int32) {
        service.currentChannel = radioChannel
        service.streamStartTime = Date()
        service.playerStartTime = .distantPast  // long enough to have opened
        service.lastActiveDecodedAudio = decodedSoFar
        service.isActiveSession = true
    }

    private func vlc(_ state: VLCMediaPlayerState, readBytes: Int32, playedBuffers: Int32, timeMs: Int32,
                     decoded: Int32? = nil, inputBitrate: Float = 0) {
        stub.stubState = state
        stub.stubMedia.readBytes = readBytes
        stub.stubMedia.playedAudioBuffers = playedBuffers
        stub.stubMedia.stubDecodedAudio = decoded ?? playedBuffers * 2 + 1
        stub.stubMedia.stubInputBitrate = inputBitrate
        stub.stubTimeMs = timeMs
    }

    // MARK: - Slow download: decodedAudio 0 with a stale inputBitrate > 0

    private func assertNeverPlayedHalts(_ state: VLCMediaPlayerState, radio: Bool,
                                        file: StaticString = #filePath, line: UInt = #line) {
        if radio { activateRadio(decodedSoFar: 0) } else { activateLibrary(decodedSoFar: 0) }
        vlc(state, readBytes: 907_986, playedBuffers: 0, timeMs: 0, decoded: 0, inputBitrate: 0.9)

        service.syncState()

        XCTAssertEqual(service.error, neverPlayedMessage, file: file, line: line)
        XCTAssertFalse(service.isBuffering, "Must not spin forever", file: file, line: line)
        XCTAssertFalse(service.isActiveSession, file: file, line: line)
        if !radio { XCTAssertEqual(service.currentQueueIndex, 0, file: file, line: line) }
    }

    func testLibraryEndedNoDecodeStaleBitrateShowsError() { assertNeverPlayedHalts(.ended, radio: false) }
    func testLibraryStoppedNoDecodeStaleBitrateShowsError() { assertNeverPlayedHalts(.stopped, radio: false) }
    func testRadioStoppedNoDecodeStaleBitrateShowsError() { assertNeverPlayedHalts(.stopped, radio: true) }
    func testRadioEndedNoDecodeStaleBitrateShowsError() { assertNeverPlayedHalts(.ended, radio: true) }

    // MARK: - Still filling: non-terminal states keep the spinner

    private func assertStillFilling(_ state: VLCMediaPlayerState, radio: Bool,
                                    file: StaticString = #filePath, line: UInt = #line) {
        if radio { activateRadio(decodedSoFar: 0) } else { activateLibrary(decodedSoFar: 0) }
        vlc(state, readBytes: 120_000, playedBuffers: 0, timeMs: 0, decoded: 0, inputBitrate: 0.9)

        service.syncState()

        XCTAssertTrue(service.isBuffering, "Initial buffer fill must keep the spinner", file: file, line: line)
        XCTAssertFalse(service.isPlaying, file: file, line: line)
        XCTAssertNil(service.error, file: file, line: line)
        XCTAssertTrue(service.isActiveSession, file: file, line: line)
    }

    func testBufferingStillFillingKeepsSpinner() { assertStillFilling(.buffering, radio: false) }
    func testOpeningStillFillingKeepsSpinner() { assertStillFilling(.opening, radio: false) }
    func testRadioBufferingStillFillingKeepsSpinner() { assertStillFilling(.buffering, radio: true) }
    func testRadioOpeningStillFillingKeepsSpinner() { assertStillFilling(.opening, radio: true) }

    func testErrorWithStaleBitrateShowsPlaybackError() {
        activateRadio(decodedSoFar: 0)
        vlc(.error, readBytes: 120_000, playedBuffers: 0, timeMs: 0, decoded: 0, inputBitrate: 0.9)

        service.syncState()

        XCTAssertEqual(service.error, "Stream playback error")
        XCTAssertFalse(service.isBuffering)
    }

    /// libVLC reports a station it can't open as .error, and .stopped right after.
    func testRadioThatCannotOpenIsRetried() {
        activateRadio(decodedSoFar: 0)
        vlc(.error, readBytes: 0, playedBuffers: 0, timeMs: 0, decoded: 0)

        service.syncState()
        stub.stubState = .stopped
        service.syncState()

        XCTAssertNil(service.error)
        XCTAssertTrue(service.isBuffering)
        XCTAssertNotNil(service.probeStartTime, "Must ask the server before giving up")
    }

    func testRadioErrorAfterPlayingIsNotRetried() {
        activateRadio(decodedSoFar: 500)
        vlc(.error, readBytes: 907_986, playedBuffers: 250, timeMs: 6_000)

        service.syncState()
        stub.stubState = .stopped
        service.syncState()

        XCTAssertEqual(service.error, "Stream playback error")
        XCTAssertNil(service.probeStartTime)
        XCTAssertFalse(service.isActiveSession)
        XCTAssertFalse(service.isBuffering)
    }

    // MARK: - Library

    func testLibraryEndedWithoutPlayingShowsErrorAndDoesNotAdvance() {
        activateLibrary(decodedSoFar: 0)
        vlc(.ended, readBytes: 907_986, playedBuffers: 0, timeMs: 0)

        service.syncState()

        XCTAssertEqual(service.error, neverPlayedMessage)
        XCTAssertEqual(service.currentQueueIndex, 0, "A track that never played must not auto-advance")
        XCTAssertFalse(service.isActiveSession)
        XCTAssertFalse(service.isBuffering)
    }

    func testLibraryStoppedWithoutPlayingShowsError() {
        activateLibrary(decodedSoFar: 0)
        vlc(.stopped, readBytes: 907_986, playedBuffers: 0, timeMs: 0)

        service.syncState()

        XCTAssertEqual(service.error, neverPlayedMessage)
        XCTAssertEqual(service.currentQueueIndex, 0)
        XCTAssertFalse(service.isActiveSession)
        XCTAssertFalse(service.isBuffering, "Must not leave a spinner up forever")
    }

    /// parity-fu3: a library error before anything played says so, and halts.
    func testLibraryErrorBeforePlayingShowsCouldNotBePlayed() {
        activateLibrary(decodedSoFar: 0)
        vlc(.error, readBytes: 120_000, playedBuffers: 0, timeMs: 0)

        service.syncState()
        stub.stubState = .stopped
        service.syncState()

        XCTAssertEqual(service.error, neverPlayedMessage)
        XCTAssertEqual(service.currentQueueIndex, 0, "An error must not auto-advance")
        XCTAssertFalse(service.isActiveSession)
        XCTAssertFalse(service.isBuffering)
    }

    /// parity-fu3: a library error mid-track shows "Playback error" and halts.
    func testLibraryErrorMidTrackShowsPlaybackError() {
        activateLibrary(decodedSoFar: 800)
        vlc(.error, readBytes: 600_000, playedBuffers: 425, timeMs: 17_929)

        service.syncState()
        stub.stubState = .stopped
        service.syncState()

        XCTAssertEqual(service.error, "Playback error")
        XCTAssertEqual(service.currentQueueIndex, 0, "An error must not auto-advance")
        XCTAssertFalse(service.isPlaying)
        XCTAssertFalse(service.isBuffering)
    }

    func testLibraryRealEndStillAdvances() {
        activateLibrary(decodedSoFar: 800)
        vlc(.ended, readBytes: 600_000, playedBuffers: 425, timeMs: 17_929)

        service.syncState()

        XCTAssertNil(service.error)
        XCTAssertEqual(service.currentQueueIndex, 1, "Natural end of a played track must auto-advance")
    }

    // MARK: - Radio

    func testRadioStoppedWithBytesButNoAudioShowsError() {
        activateRadio(decodedSoFar: 0)
        vlc(.stopped, readBytes: 907_986, playedBuffers: 0, timeMs: 0)

        service.syncState()

        XCTAssertEqual(service.error, neverPlayedMessage)
        XCTAssertFalse(service.isActiveSession)
    }

    func testRadioStoppedAfterRealPlaybackShowsNoError() {
        activateRadio(decodedSoFar: 500)
        vlc(.stopped, readBytes: 907_986, playedBuffers: 250, timeMs: 6_000)

        service.syncState()

        XCTAssertNil(service.error, "Unchanged: a stream that did play keeps the old no-error behaviour")
    }

    func testRadioEndedAfterRealPlaybackIsSilentNoOp() {
        activateRadio(decodedSoFar: 500)
        vlc(.ended, readBytes: 907_986, playedBuffers: 250, timeMs: 6_000)

        service.syncState()

        XCTAssertNil(service.error)
        XCTAssertFalse(service.isBuffering)
    }

    /// An Icecast server at its listener cap closes with an empty body: VLC
    /// reaches .ended with 0 bytes.  Treat it like a 0-byte .stopped — probe
    /// and retry — instead of failing immediately.
    /// Residual risk: sends a real HEAD to 127.0.0.1:9 (no probe seam); a 2 s re-probe may outlive the test but bails on its own channel id.
    func testRadioEndedZeroBytesProbesAndRetries() {
        service.currentChannel = Channel(
            id: "j41-radio-probe", name: "J41 Probe",
            streamURL: URL(string: "http://127.0.0.1:9/radio")!, group: "Test"
        )
        service.streamStartTime = Date()
        service.lastActiveDecodedAudio = 0
        service.isActiveSession = true
        vlc(.ended, readBytes: 0, playedBuffers: 0, timeMs: 0, decoded: 0)

        service.syncState()

        XCTAssertNil(service.error, "0-byte end must retry, not fail")
        XCTAssertTrue(service.isBuffering, "Spinner stays up while probing")
        XCTAssertNotNil(service.probeStartTime, "Probe-and-retry chain started")
        XCTAssertFalse(service.isActiveSession)
    }

    // MARK: - Just started

    /// A fresh player is .stopped until it opens, and the bytes may be counted
    /// before that (beads_mobilemusic-2zgi, -hxpt).
    func testStoppedRightAfterTheStartIsNotAFailure() {
        for start in [{ self.activateLibrary(decodedSoFar: 0) }, { self.activateRadio(decodedSoFar: 0) }] {
            start()
            service.playerStartTime = Date()
            service.isBuffering = true
            vlc(.stopped, readBytes: 907_986, playedBuffers: 0, timeMs: 0)

            service.syncState()

            XCTAssertNil(service.error)
            XCTAssertTrue(service.isActiveSession)
            XCTAssertTrue(service.isBuffering)
            service.stop()
        }
    }

    // MARK: - User stop

    func testUserStopShowsNoError() {
        activateLibrary(decodedSoFar: 0)
        vlc(.stopped, readBytes: 907_986, playedBuffers: 0, timeMs: 0)

        service.stop()
        service.syncState()

        XCTAssertNil(service.error, "Pressing stop must never surface an error")
    }

    // MARK: - n1y3: the play/pause button (parity-t68.64)

    /// A station that played and then failed: VLC .error, nothing retries.
    private func failAfterPlaying() {
        activateRadio(decodedSoFar: 500)
        vlc(.error, readBytes: 907_986, playedBuffers: 250, timeMs: 6_000)
        service.syncState()
        XCTAssertEqual(service.error, "Stream playback error")
        XCTAssertTrue(service.isActiveSession, "precondition: the generic .error branch keeps the session")
    }

    func testPauseDuringTheDebounceShowsPlayAndStartsNoStream() {
        service.currentChannel = radioChannel
        service.lastTeardownTime = Date()  // a recent teardown: play() waits 1.5 s
        service.play(channel: radioChannel)
        let start = service.pendingPlayWorkItem
        XCTAssertNotNil(start)
        XCTAssertTrue(service.buttonPauses, "connecting shows Pause")

        service.pause()

        XCTAssertFalse(service.buttonPauses)
        XCTAssertEqual(start?.isCancelled, true, "the pending start is cancelled")
        let waited = expectation(description: "debounce window passes")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.7) { waited.fulfill() }
        wait(for: [waited], timeout: 3)
        XCTAssertFalse(service.isActiveSession, "no stream started")
        XCTAssertFalse(service.buttonPauses)
    }

    func testAnErrorWithNothingPendingShowsPlayAndATapReopens() {
        failAfterPlaying()
        XCTAssertFalse(service.buttonPauses)

        service.lastToggleTime = .distantPast
        service.togglePlayPause()

        XCTAssertNotNil(service.pendingPlayWorkItem, "Play reopens the station")
        XCTAssertNil(service.error)
        XCTAssertTrue(service.buttonPauses, "and it is connecting again")
    }

    func testAPendingReconnectShowsPause() {
        failAfterPlaying()
        XCTAssertTrue(service.claimReconnectGuard(path: "test"))
        XCTAssertTrue(service.buttonPauses, "a retry is on its way")
        service.releaseReconnectGuard()
        XCTAssertFalse(service.buttonPauses)
    }

    func testRadioThatEndsAfterPlayingShowsPlay() {
        activateRadio(decodedSoFar: 500)
        vlc(.ended, readBytes: 907_986, playedBuffers: 250, timeMs: 6_000)

        service.syncState()

        XCTAssertFalse(service.isPlaying)
        XCTAssertFalse(service.isActiveSession)
        XCTAssertFalse(service.buttonPauses, "silent and nothing reconnects: Play, as idle")
    }

    // A reconnect cancelled without releasing its guard showed Pause on what
    // came next, and Play couldn't resume for up to 120 s.

    func testALibraryTrackReleasesTheGuardOfAStationsRetries() {
        activateRadio(decodedSoFar: 500)
        service.scheduleDeferredReconnect(for: radioChannel)  // claims the guard
        XCTAssertNotNil(service.reconnectInFlightSince)
        let api = NavidromeAPI(host: URL(string: "http://127.0.0.1:1")!, username: "u", password: "p")
        let track = makeTrack(id: "n1y3", title: "T")

        service.startLibraryTrack(track, inQueue: [track], at: 0, via: api)
        service.pause()

        XCTAssertNil(service.reconnectInFlightSince)
        XCTAssertNil(service.deferredReconnectWorkItem)
        XCTAssertFalse(service.buttonPauses)
    }

    func testALibraryTrackReleasesTheGuardOfADebouncedReconnect() {
        activateRadio(decodedSoFar: 500)
        XCTAssertTrue(service.claimReconnectGuard(path: "path-monitor"))
        service.isActiveSession = false
        service.lastTeardownTime = Date()
        service.play(channel: radioChannel, userInitiated: false)  // owns the guard through its debounce
        XCTAssertTrue(service.pendingPlayOwnsReconnectGuard)
        let api = NavidromeAPI(host: URL(string: "http://127.0.0.1:1")!, username: "u", password: "p")
        let track = makeTrack(id: "n1y3", title: "T")

        service.startLibraryTrack(track, inQueue: [track], at: 0, via: api)
        service.pause()

        XCTAssertNil(service.reconnectInFlightSince)
        XCTAssertFalse(service.pendingPlayOwnsReconnectGuard)
        XCTAssertFalse(service.buttonPauses)
    }

    func testPausingALibraryTrackReleasesAGuard() {
        let api = NavidromeAPI(host: URL(string: "http://127.0.0.1:1")!, username: "u", password: "p")
        let track = makeTrack(id: "n1y3", title: "T")
        service.startLibraryTrack(track, inQueue: [track], at: 0, via: api)
        XCTAssertTrue(service.claimReconnectGuard(path: "test"))

        service.pause()

        XCTAssertNil(service.reconnectInFlightSince)
        XCTAssertFalse(service.buttonPauses)
    }

    func testStopDuringADeferredReconnectShowsPlay() {
        activateRadio(decodedSoFar: 500)
        service.scheduleDeferredReconnect(for: radioChannel)
        XCTAssertTrue(service.buttonPauses, "a retry of the loaded station is pending")

        service.stop()

        XCTAssertNil(service.reconnectInFlightSince)
        XCTAssertNil(service.deferredReconnectWorkItem)
        XCTAssertFalse(service.buttonPauses)
    }
}
#endif
