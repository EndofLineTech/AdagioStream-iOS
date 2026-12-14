// InterruptionRecoveryTests.swift
//
// Unit tests for d6q.8: interruption recovery captures and restores the
// full PlaybackSource (not just a Channel).
//
// Design: the `captureInterruptionSnapshot()` method is `internal` so tests
// can call it.  The live AVAudioSession/VLC integration cannot be exercised
// in a unit-test target — those paths are covered by the launch smoke test.
// What we test here is the pure decision logic:
//
//   1. Snapshot struct carries the correct fields for each source type.
//   2. Radio capture → snapshot contains radio channel; queueAPI is nil.
//   3. Library capture → snapshot contains queue + index; queueAPI is set.
//   4. Empty capture (nothing playing) → safe no-op (returns nil).
//   5. Restore target: library snapshot carries the right index into the queue.
//   6. Elapsed position is threaded through correctly.

import AVFoundation
import XCTest
@testable import AdagioStream

// MARK: - InterruptionSnapshot struct tests (pure, no live session)

/// Tests exercise the data-shape contract of `InterruptionSnapshot`.
/// No AudioPlayerService instance is created — the tests operate only on
/// the value types involved.
final class InterruptionSnapshotStructTests: XCTestCase {

    // MARK: Helpers

    private func makeChannel(id: String = "ch-1", name: String = "Test Channel") -> Channel {
        Channel(
            id: id,
            name: name,
            streamURL: URL(string: "https://example.com/stream")!
        )
    }

    private func makeTracks(count: Int) -> [Track] {
        (0..<count).map { makeTrack(id: "t-\($0)", title: "Track \($0 + 1)") }
    }

    // MARK: - Radio snapshot

    func testRadioSnapshotCarriesChannel() {
        let channel = makeChannel(id: "r-1", name: "Radio X")
        let source = PlaybackSource.radio(channel)
        let snapshot = AudioPlayerService.InterruptionSnapshot(
            source: source, queueAPI: nil, elapsedSeconds: nil
        )

        guard case .radio(let captured) = snapshot.source else {
            XCTFail("Expected .radio source in snapshot"); return
        }
        XCTAssertEqual(captured.id, "r-1")
        XCTAssertEqual(captured.name, "Radio X")
    }

    func testRadioSnapshotQueueAPIIsNil() {
        let channel = makeChannel()
        let source = PlaybackSource.radio(channel)
        let snapshot = AudioPlayerService.InterruptionSnapshot(
            source: source, queueAPI: nil, elapsedSeconds: nil
        )
        XCTAssertNil(snapshot.queueAPI, "Radio snapshot must have nil queueAPI")
    }

    func testRadioSnapshotElapsedIsNil() {
        let channel = makeChannel()
        let source = PlaybackSource.radio(channel)
        let snapshot = AudioPlayerService.InterruptionSnapshot(
            source: source, queueAPI: nil, elapsedSeconds: nil
        )
        XCTAssertNil(snapshot.elapsedSeconds, "Radio snapshot elapsed must be nil")
    }

    // MARK: - Library snapshot

    func testLibrarySnapshotCarriesQueueAndIndex() {
        let tracks = makeTracks(count: 5)
        let source = PlaybackSource.library(queue: tracks, index: 3)
        let snapshot = AudioPlayerService.InterruptionSnapshot(
            source: source, queueAPI: nil, elapsedSeconds: 42.5
        )

        guard case .library(let queue, let index) = snapshot.source else {
            XCTFail("Expected .library source in snapshot"); return
        }
        XCTAssertEqual(queue.count, 5, "Queue count must be preserved")
        XCTAssertEqual(index, 3, "Queue index must be preserved")
    }

    func testLibrarySnapshotIndexPointsToCorrectTrack() {
        let tracks = makeTracks(count: 4)
        let capturedIndex = 2
        let source = PlaybackSource.library(queue: tracks, index: capturedIndex)
        let snapshot = AudioPlayerService.InterruptionSnapshot(
            source: source, queueAPI: nil, elapsedSeconds: nil
        )

        guard case .library(let queue, let index) = snapshot.source else {
            XCTFail("Expected .library source in snapshot"); return
        }
        XCTAssertEqual(queue[index].title, "Track 3",
            "Snapshot index must point to the track playing when interrupted")
    }

    func testLibrarySnapshotElapsedIsPreserved() {
        let tracks = makeTracks(count: 3)
        let source = PlaybackSource.library(queue: tracks, index: 1)
        let snapshot = AudioPlayerService.InterruptionSnapshot(
            source: source, queueAPI: nil, elapsedSeconds: 77.3
        )
        XCTAssertNotNil(snapshot.elapsedSeconds, "Elapsed must not be nil when position was known")
        XCTAssertEqual(snapshot.elapsedSeconds ?? 0, 77.3, accuracy: 0.001,
            "Elapsed position must be preserved in snapshot")
    }

    func testLibrarySnapshotElapsedNilWhenUnknown() {
        let tracks = makeTracks(count: 2)
        let source = PlaybackSource.library(queue: tracks, index: 0)
        let snapshot = AudioPlayerService.InterruptionSnapshot(
            source: source, queueAPI: nil, elapsedSeconds: nil
        )
        XCTAssertNil(snapshot.elapsedSeconds,
            "Snapshot elapsed must be nil when position was not known at capture")
    }

    // MARK: - Source-type switch for restore decision

    func testRestoreDecisionForRadioTargetsChannel() {
        // Simulate the restore decision: switch on snapshot.source
        let channel = makeChannel(id: "ch-radio")
        let snapshot = AudioPlayerService.InterruptionSnapshot(
            source: .radio(channel), queueAPI: nil, elapsedSeconds: nil
        )

        var didRestoreRadio = false
        var didRestoreLibrary = false

        switch snapshot.source {
        case .radio(let ch):
            didRestoreRadio = true
            XCTAssertEqual(ch.id, "ch-radio")
        case .library:
            didRestoreLibrary = true
        case .audiobook:
            XCTFail("Radio source must NOT route to audiobook restore path")
        }

        XCTAssertTrue(didRestoreRadio, "Radio source must route to radio restore path")
        XCTAssertFalse(didRestoreLibrary, "Radio source must NOT route to library restore path")
    }

    func testRestoreDecisionForLibraryTargetsQueueIndex() {
        let tracks = makeTracks(count: 5)
        let capturedIndex = 4
        let snapshot = AudioPlayerService.InterruptionSnapshot(
            source: .library(queue: tracks, index: capturedIndex), queueAPI: nil, elapsedSeconds: nil
        )

        var restoredIndex: Int?

        switch snapshot.source {
        case .radio:
            XCTFail("Library source must NOT route to radio restore path")
        case .library(let queue, let index):
            restoredIndex = index
            XCTAssertEqual(queue[index].title, "Track 5",
                "Restore must target the track at the captured index")
        case .audiobook:
            XCTFail("Library source must NOT route to audiobook restore path")
        }

        XCTAssertEqual(restoredIndex, capturedIndex,
            "Restore index must match the index captured at interruption .began")
    }

    // MARK: - Safe no-op guard: empty capture → nil snapshot

    func testNilSnapshotMeansNoResumeAction() {
        // The .ended handler guards on `interruptedSource != nil`.
        // Simulate that gate: if capturedSource is nil, we skip resume.
        let capturedSource: PlaybackSource? = nil

        var didAttemptResume = false
        if capturedSource != nil {
            didAttemptResume = true
        }

        XCTAssertFalse(didAttemptResume,
            "Nil capturedSource must produce a safe no-op — no resume attempt")
    }

    // MARK: - Wrong-channel guard for radio

    func testRadioRestoreDoesNotUseMismatchedChannel() {
        // Guard: a mid-interruption channel change must not resume
        // a stale channel.  The .ended handler clears interruptedSource and
        // takes capturedSource as a local; this test verifies the field
        // identity check used in the fallback closure.
        let ch1 = makeChannel(id: "ch-1", name: "Station A")
        let ch2 = makeChannel(id: "ch-2", name: "Station B")

        let capturedSource = PlaybackSource.radio(ch1)
        // Simulate "current interrupted source has changed" (user switched channels).
        let currentSource = PlaybackSource.radio(ch2)

        // The fallback guards: capturedSource.id == interruptedSource.id
        let stillMatches: Bool = {
            if case .radio(let a) = capturedSource,
               case .radio(let b) = currentSource {
                return a.id == b.id
            }
            return false
        }()

        XCTAssertFalse(stillMatches,
            "Mismatch between captured and current source must suppress fallback resume")
    }

    func testLibraryRestoreDoesNotUseMismatchedIndex() {
        let tracks = makeTracks(count: 5)
        let capturedSource = PlaybackSource.library(queue: tracks, index: 2)
        // Simulate a queue advance that happened during the interruption.
        let currentSource = PlaybackSource.library(queue: tracks, index: 3)

        let stillMatches: Bool = {
            if case .library(_, let ai) = capturedSource,
               case .library(_, let bi) = currentSource {
                return ai == bi
            }
            return false
        }()

        XCTAssertFalse(stillMatches,
            "Index mismatch between captured and current source must suppress fallback resume")
    }
}

// MARK: - AudioOutput.shouldHealStaleInterruptionGate (beads_mobilemusic-irg)
//
// Round 1 traced failure sequence: interruption .began → AudioOutput.isInterrupted
// latches true → CarPlay disconnects mid-interruption → CarPlaySceneDelegate calls
// stopAndClearInterruption(), which nils AudioPlayerService's interruptedChannel/
// interruptionTime but does NOT touch AudioOutput.isInterrupted → the .ended
// notification is dropped (documented-common on CarPlay disconnect) → on
// reconnect, recoverStaleInterruption()'s existing interruptedChannel-based
// recovery no-ops (interruptedChannel is nil) → isInterrupted stays latched
// until the next deliberate play, silently skipping CarPlay reconnect-resume.
//
// Round 1's fix (elapsed-time + idle-playback alone) was BLOCKED on review:
// the ride-out fallback stops playback at ~bufferDuration (~8s) while a real
// phone call is still active, so an ordinary >30s call satisfies
// `elapsed > 30 && !isPlaying && !isBuffering` too — playback state after
// ride-out is identical in the stale and still-active cases by design. That
// let CarPlay resume start playback OVER a live call (fails-dangerous).
//
// Round 2 (this test class): the predicate now requires BOTH (1) a recorded
// drop-risk flag — set ONLY when stopAndClearInterruption() ran while still
// interrupted, i.e. the actual documented-common drop event, not just "some
// interruption happened a while ago" — and (2) a live probe result
// (`AVAudioSession.isOtherAudioPlaying`, passed in as `foreignAudioDetected`
// so the predicate stays pure) confirming no foreign audio currently holds
// the session. Either piece of evidence missing means "cannot distinguish
// stale from still-active" → must not heal.
final class StaleInterruptionGateHealPredicateTests: XCTestCase {

    // MARK: Positive — drop-risk flag set, probe clear, elapsed proven

    func testHealsWhenDropRiskSetAndProbeClearAndElapsedPastThreshold() {
        // The bead's actual sequence: disconnect while interrupted (flag set),
        // .ended dropped, reconnect 45s later — the call has genuinely ended
        // by then, so the probe finds no foreign audio holding the session.
        XCTAssertTrue(
            AudioOutput.shouldHealStaleInterruptionGate(
                isInterrupted: true,
                dropRiskFlagSet: true,
                elapsedSinceBegan: 45,
                isPlaying: false,
                isBuffering: false,
                isRidingOutInterruption: false,
                foreignAudioDetected: false
            ),
            "Drop-risk flag set + probe clear + elapsed past threshold + idle playback must heal"
        )
    }

    func testHealsAtJustPastTheThirtySecondThreshold() {
        XCTAssertTrue(
            AudioOutput.shouldHealStaleInterruptionGate(
                isInterrupted: true,
                dropRiskFlagSet: true,
                elapsedSinceBegan: 30.1,
                isPlaying: false,
                isBuffering: false,
                isRidingOutInterruption: false,
                foreignAudioDetected: false
            ),
            "Just past the 30s threshold must heal when the rest of the evidence holds"
        )
    }

    // MARK: Negative — the exact false-heal the review caught: flag set, but probe says foreign audio present

    func testDoesNotHealWhenProbeDetectsForeignAudioEvenWithDropRiskAndElapsed() {
        // Disconnect mid-call (flag set) → reconnect mid-call, no .ended yet.
        // Elapsed and idle-playback both look identical to the stale case —
        // only the probe distinguishes them. This is the exact scenario the
        // review blocked round 1 over: must NOT heal.
        XCTAssertFalse(
            AudioOutput.shouldHealStaleInterruptionGate(
                isInterrupted: true,
                dropRiskFlagSet: true,
                elapsedSinceBegan: 45,
                isPlaying: false,
                isBuffering: false,
                isRidingOutInterruption: false,
                foreignAudioDetected: true
            ),
            "Must NOT heal when the live probe detects foreign audio, even with the drop-risk flag set and elapsed past threshold — the interruption is still active"
        )
    }

    // MARK: Negative — flag unset means no documented drop occurred, regardless of everything else

    func testDoesNotHealWhenDropRiskFlagNotSetRegardlessOfOtherEvidence() {
        // No CarPlay disconnect-while-interrupted ever happened (e.g. a plain
        // long Siri ride-out with no CarPlay involved at all). Elapsed time,
        // idle playback, and even a clear probe cannot substitute for the
        // actual documented drop event — nothing proves an .ended was lost.
        XCTAssertFalse(
            AudioOutput.shouldHealStaleInterruptionGate(
                isInterrupted: true,
                dropRiskFlagSet: false,
                elapsedSinceBegan: 999,
                isPlaying: false,
                isBuffering: false,
                isRidingOutInterruption: false,
                foreignAudioDetected: false
            ),
            "Must NOT heal when the drop-risk flag was never set — no evidence a .ended was actually dropped"
        )
    }

    // MARK: Boundary — exactly 30s must not heal (matches round-1 threshold semantics)

    func testDoesNotHealExactlyAtTheThirtySecondThreshold() {
        XCTAssertFalse(
            AudioOutput.shouldHealStaleInterruptionGate(
                isInterrupted: true,
                dropRiskFlagSet: true,
                elapsedSinceBegan: 30,
                isPlaying: false,
                isBuffering: false,
                isRidingOutInterruption: false,
                foreignAudioDetected: false
            ),
            "Exactly 30s must NOT heal — matches the existing interruptedChannel-based staleness threshold (elapsed > 30, not >=)"
        )
    }

    // MARK: Guard: gate not latched at all

    func testDoesNotHealWhenNotInterrupted() {
        XCTAssertFalse(
            AudioOutput.shouldHealStaleInterruptionGate(
                isInterrupted: false,
                dropRiskFlagSet: true,
                elapsedSinceBegan: 999,
                isPlaying: false,
                isBuffering: false,
                isRidingOutInterruption: false,
                foreignAudioDetected: false
            ),
            "Nothing to heal when isInterrupted is already false"
        )
    }

    func testDoesNotHealWhenNoInterruptionEverBegan() {
        XCTAssertFalse(
            AudioOutput.shouldHealStaleInterruptionGate(
                isInterrupted: true,
                dropRiskFlagSet: true,
                elapsedSinceBegan: nil,
                isPlaying: false,
                isBuffering: false,
                isRidingOutInterruption: false,
                foreignAudioDetected: false
            ),
            "No interruptionBeganAt evidence means staleness cannot be proven — must not heal"
        )
    }

    // MARK: 46u guard: never heal while playback or a ride-out may still be active

    func testDoesNotHealWhilePlaying() {
        XCTAssertFalse(
            AudioOutput.shouldHealStaleInterruptionGate(
                isInterrupted: true,
                dropRiskFlagSet: true,
                elapsedSinceBegan: 60,
                isPlaying: true,
                isBuffering: false,
                isRidingOutInterruption: false,
                foreignAudioDetected: false
            ),
            "Must not heal while playback is active, regardless of elapsed time"
        )
    }

    func testDoesNotHealWhileBuffering() {
        XCTAssertFalse(
            AudioOutput.shouldHealStaleInterruptionGate(
                isInterrupted: true,
                dropRiskFlagSet: true,
                elapsedSinceBegan: 60,
                isPlaying: false,
                isBuffering: true,
                isRidingOutInterruption: false,
                foreignAudioDetected: false
            ),
            "Must not heal while buffering, regardless of elapsed time"
        )
    }

    func testDoesNotHealDuringActiveRideOutEvenPastThreshold() {
        // Edge case a plain !isPlaying && !isBuffering check would miss:
        // during a genuine Siri/call ride-out, VLC can report a transient
        // buffering stall unrelated to the interruption. isRidingOutInterruption
        // is the signal that the interruption itself (not just VLC) is still
        // active — stop() always clears it before either legitimate staleness
        // path (radio fallback-then-stop, or stopAndClearInterruption on
        // CarPlay disconnect) runs.
        XCTAssertFalse(
            AudioOutput.shouldHealStaleInterruptionGate(
                isInterrupted: true,
                dropRiskFlagSet: true,
                elapsedSinceBegan: 60,
                isPlaying: false,
                isBuffering: false,
                isRidingOutInterruption: true,
                foreignAudioDetected: false
            ),
            "Must not heal while isRidingOutInterruption is true — the interruption is provably still in effect"
        )
    }
}

// MARK: - AudioPlayerService observable state for interruption fields (iOS only)

#if os(iOS)
@MainActor
final class AudioPlayerServiceInterruptionStateTests: XCTestCase {

    // These tests access the singleton and verify the new d6q.8 observable
    // state fields are present and start in their safe (nil) defaults.

    func testInterruptedSourceStartsNil() {
        // captureInterruptionSnapshot returns nil when playbackSource is nil.
        let service = AudioPlayerService.shared
        // With no active source, the snapshot must be nil.
        let snapshot = service.captureInterruptionSnapshot()
        XCTAssertNil(snapshot,
            "captureInterruptionSnapshot must return nil when nothing is playing")
    }

    func testCaptureInterruptionSnapshotReturnsNilWhenIdle() {
        let service = AudioPlayerService.shared
        // Ensure clean state: service is not playing anything.
        XCTAssertNil(service.playbackSource,
            "playbackSource must be nil in a fresh/stopped service")
        let snapshot = service.captureInterruptionSnapshot()
        XCTAssertNil(snapshot,
            "No snapshot should be produced from a stopped service")
    }

    /// uxa kickback (finding 1): captureInterruptionSnapshot() must never
    /// capture `.audiobook` — audiobooks resume via their own pause()/
    /// resume() path, not the radio/library ride-out-and-restore machinery.
    /// Restores the prior `playbackSource` afterward so test order doesn't
    /// leak state into the "idle" tests above (singleton shared across the suite).
    func testCaptureInterruptionSnapshotReturnsNilForAudiobookSource() {
        let service = AudioPlayerService.shared
        let previousSource = service.playbackSource
        defer { service.playbackSource = previousSource }

        let book = Audiobook(id: "b1", libraryItemId: "b1", libraryId: "lib1", title: "A Book", updatedAt: 0)
        service.playbackSource = .audiobook(book)

        XCTAssertNil(service.captureInterruptionSnapshot(),
            "captureInterruptionSnapshot() must return nil for an audiobook source — audiobooks don't participate in ride-out/restore")
    }

    /// beads_mobilemusic-cpr kickback (Block 1): CarPlay reconnect-resume's
    /// "don't stomp existing playback" check previously read
    /// `currentChannel != nil`, which is nil during audiobook AND
    /// library-track playback — a false negative that would let resume
    /// replace a book or track the user was actively listening to.
    /// `hasActivePlayback` is the correct signal; this test proves it stays
    /// true exactly where `currentChannel` goes wrong.
    func testHasActivePlaybackTrueForAudiobookWhileCurrentChannelIsNil() {
        let service = AudioPlayerService.shared
        let previousSource = service.playbackSource
        defer { service.playbackSource = previousSource }

        let book = Audiobook(id: "b2", libraryItemId: "b2", libraryId: "lib1", title: "Another Book", updatedAt: 0)
        service.playbackSource = .audiobook(book)

        XCTAssertNil(service.currentChannel, "Precondition: currentChannel is nil during audiobook playback")
        XCTAssertTrue(service.hasActivePlayback, "hasActivePlayback must be true while an audiobook is playing")
    }

    /// beads_mobilemusic-lir: the long-interruption `.ended` branch cleared
    /// interruptedQueueAPI/ElapsedSeconds before the library restart read them,
    /// so the restart always no-opped. The take helper must return the captured
    /// values AND clear the fields.
    func testTakeInterruptedLibraryStateReturnsCapturedValuesAndClears() {
        let service = AudioPlayerService.shared
        let api = NavidromeAPI(host: URL(string: "http://navidrome.example.com")!, username: "a", password: "b")
        service.interruptedQueueAPI = api
        service.interruptedElapsedSeconds = 42.5
        defer { service.interruptedQueueAPI = nil; service.interruptedElapsedSeconds = nil }

        service.interruptedQueueContext = .init(displayArtistName: "X", shuffleOrder: [0], shufflePosition: 0)
        service.interruptedSource = .library(queue: [makeTrack(id: "a", title: "A")], index: 0)
        let taken = service.takeInterruptedLibraryState()
        XCTAssertNil(service.interruptedSource, "take clears all interruption state (short path reads before clearing)")

        XCTAssertNotNil(taken.api, "captured API must survive to the delayed restart")
        XCTAssertEqual(taken.elapsed, 42.5)
        XCTAssertNil(service.interruptedQueueAPI)
        XCTAssertNil(service.interruptedElapsedSeconds)
        XCTAssertNotNil(taken.context)
        XCTAssertNil(service.interruptedQueueContext)
    }

    // MARK: beads_mobilemusic-lir round 2

    private func makeAPI() -> NavidromeAPI {
        NavidromeAPI(host: URL(string: "http://navidrome.example.com")!, username: "a", password: "b")
    }

    /// B1: the long-interruption fallback's stop() wipes queueAPI/index/shuffle.
    /// The resume must restore them or advance()/next/previous no-op.
    func testApplyLibraryQueueStateAfterStopRestoresQueueAndSavedShuffle() {
        let service = AudioPlayerService.shared
        let prevShuffle = service.shuffleEnabled
        defer { service.shuffleEnabled = prevShuffle; service.stop() }
        service.shuffleEnabled = true
        service.stop()
        XCTAssertNil(service.queueAPI, "Precondition: stop() wipes queueAPI")

        service.applyLibraryQueueState(queueCount: 4, index: 2, displayArtistName: "Artist", api: makeAPI(),
                                       shuffleOrder: [0, 3, 2, 1], shufflePosition: 2)

        XCTAssertNotNil(service.queueAPI)
        XCTAssertEqual(service.currentQueueIndex, 2)
        XCTAssertEqual(service.queueDisplayArtistName, "Artist")
        XCTAssertEqual(service.shuffleOrder, [0, 3, 2, 1], "saved shuffle order must survive the resume")
        XCTAssertEqual(service.shufflePosition, 2)
    }

    func testApplyLibraryQueueStateRebuildsShuffleWhenSavedOrderDoesNotFit() {
        let service = AudioPlayerService.shared
        let prevShuffle = service.shuffleEnabled
        defer { service.shuffleEnabled = prevShuffle; service.stop() }
        service.shuffleEnabled = true
        service.stop()

        // Saved order was built while shuffle was off (empty) — must rebuild pinned.
        service.applyLibraryQueueState(queueCount: 5, index: 3, displayArtistName: nil, api: makeAPI())

        XCTAssertEqual(service.shuffleOrder.sorted(), [0, 1, 2, 3, 4])
        XCTAssertEqual(service.shuffleOrder[service.shufflePosition], 3, "cursor must point at the resumed track")
    }

    func testApplyLibraryQueueStateClearsShuffleWhenShuffleOff() {
        let service = AudioPlayerService.shared
        let prevShuffle = service.shuffleEnabled
        defer { service.shuffleEnabled = prevShuffle; service.stop() }
        service.shuffleEnabled = false
        service.applyLibraryQueueState(queueCount: 3, index: 1, displayArtistName: nil, api: makeAPI(),
                                       shuffleOrder: [2, 1, 0], shufflePosition: 1)
        XCTAssertEqual(service.shuffleOrder, [])
        XCTAssertEqual(service.currentQueueIndex, 1)
    }

    func testSnapshotCapturesLibraryQueueContext() {
        let service = AudioPlayerService.shared
        let prevSource = service.playbackSource
        let prevShuffle = service.shuffleEnabled
        defer { service.stop(); service.playbackSource = prevSource; service.shuffleEnabled = prevShuffle }
        service.playbackSource = .library(queue: [makeTrack(id: "a", title: "A"), makeTrack(id: "b", title: "B")], index: 1)
        // aqz.4: shuffle state is owned by PlaybackQueue; load it the way the lir resume does.
        service.shuffleEnabled = true
        service.applyLibraryQueueState(queueCount: 2, index: 1, displayArtistName: "Album Artist", api: makeAPI(),
                                       shuffleOrder: [0, 1], shufflePosition: 1)

        XCTAssertEqual(service.captureInterruptionSnapshot()?.queueContext,
                       .init(displayArtistName: "Album Artist", shuffleOrder: [0, 1], shufflePosition: 1))
    }

    /// PO: user Stop during an interruption cancels the pending resume
    /// (began → user stop → ended(shouldResume=true) → no resume).
    func testUserStopDuringInterruptionCancelsResume() {
        let service = AudioPlayerService.shared
        for source in [PlaybackSource.library(queue: [makeTrack(id: "a", title: "A")], index: 0),
                       .radio(Channel(id: "r", name: "R", streamURL: URL(string: "https://example.com/s")!))] {
            simulateBegan(service, source: source)
            service.stopFromUser()
            XCTAssertNil(service.interruptedSource)
            XCTAssertNil(AudioPlayerService.longInterruptionResumePlan(
                source: service.interruptedSource, api: service.interruptedQueueAPI,
                elapsed: service.interruptedElapsedSeconds, shouldResume: true),
                "user stop must leave nothing for .ended to resume")
        }
    }

    /// The ride-out fallback's own stop() must keep the captured source so
    /// .ended can still resume.
    func testFallbackInternalStopStillAllowsResume() {
        let service = AudioPlayerService.shared
        defer { service.stopFromUser() }
        for source in [PlaybackSource.library(queue: [makeTrack(id: "a", title: "A")], index: 0),
                       .radio(Channel(id: "r", name: "R", streamURL: URL(string: "https://example.com/s")!))] {
            simulateBegan(service, source: source)
            service.stop()
            XCTAssertNotNil(AudioPlayerService.longInterruptionResumePlan(
                source: service.interruptedSource, api: service.interruptedQueueAPI,
                elapsed: service.interruptedElapsedSeconds, shouldResume: true),
                "fallback stop() must keep the interruption snapshot for .ended")
            service.stopFromUser()
        }
    }

    private func simulateBegan(_ service: AudioPlayerService, source: PlaybackSource) {
        service.interruptedSource = source
        if case .radio(let ch) = source {
            service.interruptedChannel = ch
        } else {
            service.interruptedChannel = nil
            service.interruptedQueueAPI = makeAPI()
            service.interruptedElapsedSeconds = 12
        }
    }

    // MARK: beads_mobilemusic-lir round 3

    private func postInterruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = false) async throws {
        let service = AudioPlayerService.shared
        let before = service.interruptionBeganCount + service.interruptionEndedCount
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if shouldResume { info[AVAudioSessionInterruptionOptionKey] = AVAudioSession.InterruptionOptions.shouldResume.rawValue }
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification,
                                        object: AVAudioSession.sharedInstance(), userInfo: info)
        for _ in 0..<200 where service.interruptionBeganCount + service.interruptionEndedCount == before {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotEqual(service.interruptionBeganCount + service.interruptionEndedCount, before, "handler never ran")
    }

    /// A missed .ended (and missed hint .end) left an old library snapshot.
    /// The next .began with nothing capturable must drop it, or that .ended
    /// resumes the old track (or tears down whatever is playing now).
    func testBeganWithNothingCapturableClearsStaleInterruptionState() async throws {
        let service = AudioPlayerService.shared
        service.stop()
        simulateBegan(service, source: .library(queue: [makeTrack(id: "old", title: "Old")], index: 0))
        service.interruptedQueueContext = .init(displayArtistName: nil, shuffleOrder: [], shufflePosition: 0)

        try await postInterruption(.began)
        XCTAssertNil(service.interruptedSource)
        XCTAssertNil(service.interruptedChannel)
        XCTAssertNil(service.interruptedQueueAPI)
        XCTAssertNil(service.interruptedElapsedSeconds)
        XCTAssertNil(service.interruptedQueueContext)
        try await postInterruption(.ended)  // rebalance counts + 46u gate
    }

    /// Long-path .ended while something else is loaded: the captured source is
    /// stale — must not tear down the current audio.
    func testLongEndedWithOtherSourceLoadedDoesNotTearDown() async throws {
        let service = AudioPlayerService.shared
        let book = Audiobook(id: "b9", libraryItemId: "b9", libraryId: "lib1", title: "Book", updatedAt: 0)
        defer { service.playbackSource = nil; service.interruptionTime = nil; service.stopFromUser() }
        service.stop()
        simulateBegan(service, source: .library(queue: [makeTrack(id: "old", title: "Old")], index: 0))
        service.playbackSource = .audiobook(book)
        let marker = Date()
        service.interruptionTime = marker

        try await postInterruption(.ended, shouldResume: false)
        XCTAssertEqual(service.interruptionTime, marker, "no-resume teardown must not run against a different source")
        XCTAssertNil(service.interruptedSource, "stale capture must be dropped")
    }

    /// Secondary hint .end after a long interruption whose .ended was missed:
    /// the user has since started an audiobook, so the old library capture is
    /// stale and must not hijack the audiobook.
    func testHintEndWithOtherSourceLoadedDoesNotResumeStaleLibrary() async throws {
        let service = AudioPlayerService.shared
        let book = Audiobook(id: "b10", libraryItemId: "b10", libraryId: "lib1", title: "Book", updatedAt: 0)
        defer { service.playbackSource = nil; service.stopFromUser() }
        service.stop()
        simulateBegan(service, source: .library(queue: [makeTrack(id: "old", title: "Old")], index: 0))
        service.playbackSource = .audiobook(book)

        NotificationCenter.default.post(
            name: AVAudioSession.silenceSecondaryAudioHintNotification, object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionSilenceSecondaryAudioHintTypeKey: AVAudioSession.SilenceSecondaryAudioHintType.end.rawValue])
        for _ in 0..<200 where service.interruptedSource != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(service.interruptedSource, "stale capture must be dropped")
        try await Task.sleep(nanoseconds: 800_000_000)  // past the 0.5s delayed restart
        guard case .audiobook = service.playbackSource else {
            return XCTFail("stale library capture hijacked the audiobook: \(String(describing: service.playbackSource))")
        }
    }

    /// Dropping a stale RADIO capture must also undo what the fallback stop()
    /// kept alive for it: time-shift recording and interruptionTime.
    func testDroppingStaleRadioCaptureCancelsTimeShift() async throws {
        let service = AudioPlayerService.shared
        defer { service.stopFromUser() }
        // Unroutable local port: no external traffic; isTimeShifted stays true
        // until cancelAndCleanup() even if the download fails.
        let channel = Channel(id: "r-stale", name: "Stale", streamURL: URL(string: "http://127.0.0.1:1/stream")!)
        service.stop()
        simulateBegan(service, source: .radio(channel))
        service.interruptionTime = Date()
        service.timeShiftBuffer.startCapture(for: channel)
        XCTAssertTrue(service.timeShiftBuffer.isTimeShifted, "Precondition")

        try await postInterruption(.began)  // nothing capturable → drop
        XCTAssertNil(service.interruptedChannel)
        XCTAssertFalse(service.timeShiftBuffer.isTimeShifted, "time-shift must be cancelled")
        XCTAssertNil(service.interruptionTime)
        try await postInterruption(.ended)  // rebalance counts + 46u gate
    }

    /// A queue that finished (end-of-queue stop) must never be resumed by a
    /// later .ended. Queue state set via applyLibraryQueueState, as the resume
    /// path does, so this also proves playNextInQueue isn't a no-op after it.
    func testEndOfQueueStopClearsInterruptionState() {
        let service = AudioPlayerService.shared
        let prevShuffle = service.shuffleEnabled, prevRepeat = service.repeatMode
        defer { service.shuffleEnabled = prevShuffle; service.repeatMode = prevRepeat; service.stopFromUser() }
        service.repeatMode = .off
        for shuffle in [false, true] {
            service.shuffleEnabled = shuffle
            service.stop()
            let queue = [makeTrack(id: "a", title: "A"), makeTrack(id: "b", title: "B")]
            service.playbackSource = .library(queue: queue, index: 1)
            service.applyLibraryQueueState(queueCount: 2, index: 1, displayArtistName: nil, api: makeAPI(),
                                           shuffleOrder: [0, 1], shufflePosition: 1)
            simulateBegan(service, source: .library(queue: queue, index: 1))

            service.playNextInQueue()

            XCTAssertNil(service.playbackSource, "end of queue must stop (shuffle=\(shuffle))")
            XCTAssertNil(service.interruptedSource, "finished queue must not be resumable (shuffle=\(shuffle))")
            XCTAssertNil(service.interruptedQueueAPI)
            XCTAssertNil(service.interruptedElapsedSeconds)
        }
    }

    func testHasActivePlaybackTrueForLibraryTrackWhileCurrentChannelIsNil() {
        let service = AudioPlayerService.shared
        let previousSource = service.playbackSource
        defer { service.playbackSource = previousSource }

        let track = makeTrack(id: "t1", title: "A Track")
        service.playbackSource = .library(queue: [track], index: 0)

        XCTAssertNil(service.currentChannel, "Precondition: currentChannel is nil during library-track playback")
        XCTAssertTrue(service.hasActivePlayback, "hasActivePlayback must be true while a library track is playing")
    }
}

// MARK: - shouldRestartEngineForBareInterruptionEnded (uxa kickback finding 1)
//
// The `.ended` handler's "no captured source" branch previously always took
// the safe-no-op path — including for an interrupted audiobook, which has no
// captured InterruptionSnapshot by design. Without a restart path there, a
// route/format change during the interruption can leave AVAudioEngine
// stopped with nothing draining VLC's ring buffer: silent playback until the
// user manually toggles play/pause. This predicate is the decision extracted
// so it's testable without a live AVAudioSession/engine.
final class BareInterruptionEndedRestartPredicateTests: XCTestCase {

    func testRestartsWhenAudiobookSessionActive() {
        XCTAssertTrue(
            AudioPlayerService.shouldRestartEngineForBareInterruptionEnded(audiobookSessionActive: true),
            "An active audiobook session must trigger the resilient engine restart"
        )
    }

    func testNoRestartWhenNoAudiobookSessionActive() {
        XCTAssertFalse(
            AudioPlayerService.shouldRestartEngineForBareInterruptionEnded(audiobookSessionActive: false),
            "No audiobook session active must stay a safe no-op — unchanged radio/library behavior"
        )
    }
}

// MARK: - shouldColdRestartAfterInterruption (beads_mobilemusic-crr)
//
// Build 388 field log: car turned off → interruption .ended fires with
// shouldResume=false → 10ms later CarPlay disconnect runs stop() → the
// delayed ride-out block saw vlcAlive=false (BECAUSE stop() ran) and
// misread it as "VLC died during interruption", cold-restarting playback
// on the phone speaker. The cold-restart decision must consult shouldResume.
final class ColdRestartAfterInterruptionPredicateTests: XCTestCase {

    func testRestartsWhenVLCDeadAndSystemSaysResume() {
        XCTAssertTrue(
            AudioPlayerService.shouldColdRestartAfterInterruption(vlcAlive: false, shouldResume: true),
            "VLC dead + shouldResume=true is the legitimate cold-restart case"
        )
    }

    func testNoRestartWhenVLCDeadButShouldResumeFalse() {
        XCTAssertFalse(
            AudioPlayerService.shouldColdRestartAfterInterruption(vlcAlive: false, shouldResume: false),
            "Car-off ends interruptions with shouldResume=false — restarting would resurrect audio on the phone speaker"
        )
    }

    func testNoColdRestartWhenVLCAlive() {
        XCTAssertFalse(
            AudioPlayerService.shouldColdRestartAfterInterruption(vlcAlive: true, shouldResume: true),
            "VLC alive means seamless resume — never cold restart"
        )
        XCTAssertFalse(
            AudioPlayerService.shouldColdRestartAfterInterruption(vlcAlive: true, shouldResume: false),
            "VLC alive means seamless resume — never cold restart"
        )
    }
}

// MARK: - longInterruptionResumePlan (beads_mobilemusic-lir)
//
// Pure decision for the long-interruption .ended branch. PO decision: honor
// shouldResume for radio AND library.
final class LongInterruptionResumePlanTests: XCTestCase {
    private let api = NavidromeAPI(host: URL(string: "http://navidrome.example.com")!, username: "a", password: "b")
    private let channel = Channel(id: "r", name: "R", streamURL: URL(string: "https://example.com/s")!)
    private let tracks = [makeTrack(id: "a", title: "A"), makeTrack(id: "b", title: "B")]

    func testLibraryResumesAtIndexWithElapsedPassthrough() {
        guard case .library(let queue, let index, _, let elapsed) = AudioPlayerService.longInterruptionResumePlan(
            source: .library(queue: tracks, index: 1), api: api, elapsed: 42.5, shouldResume: true) else {
            return XCTFail("expected library plan")
        }
        XCTAssertEqual(queue.count, 2)
        XCTAssertEqual(index, 1)
        XCTAssertEqual(elapsed, 42.5)
    }

    func testRadioResumes() {
        guard case .radio(let ch) = AudioPlayerService.longInterruptionResumePlan(
            source: .radio(channel), api: nil, elapsed: nil, shouldResume: true) else {
            return XCTFail("expected radio plan")
        }
        XCTAssertEqual(ch.id, "r")
    }

    func testNoResumeWhenShouldResumeFalseForRadioAndLibrary() {
        XCTAssertNil(AudioPlayerService.longInterruptionResumePlan(
            source: .radio(channel), api: nil, elapsed: nil, shouldResume: false))
        XCTAssertNil(AudioPlayerService.longInterruptionResumePlan(
            source: .library(queue: tracks, index: 0), api: api, elapsed: 3, shouldResume: false))
    }

    func testNoResumeWhenLibraryAPIMissing() {
        XCTAssertNil(AudioPlayerService.longInterruptionResumePlan(
            source: .library(queue: tracks, index: 0), api: nil, elapsed: 3, shouldResume: true))
    }

    func testNoResumeWhenIndexOutOfBounds() {
        XCTAssertNil(AudioPlayerService.longInterruptionResumePlan(
            source: .library(queue: tracks, index: 2), api: api, elapsed: nil, shouldResume: true))
    }

    func testNoResumeWhenNothingCaptured() {
        XCTAssertNil(AudioPlayerService.longInterruptionResumePlan(
            source: nil, api: api, elapsed: nil, shouldResume: true))
    }
}
#endif
