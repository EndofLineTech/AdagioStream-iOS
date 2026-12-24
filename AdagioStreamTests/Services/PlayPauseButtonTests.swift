// PlayPauseButtonTests.swift
//
// beads_mobilemusic-n1y3 (parity-t68.64): every play/pause control shows Pause
// while a station is connecting, because a tap then pauses (cancels the start).
// The icon, the VoiceOver label, the lock screen / CarPlay state and
// togglePlayPause() all read AudioPlayerService.buttonPauses, so testing the
// rule covers all of them. Service-level cases: NeverPlayedStopTests.
// Android pair: PlaybackContract.buttonPauses (beads_adagio-sb7a).

import XCTest
@testable import AdagioStream

final class PlayPauseButtonTests: XCTestCase {

    private func pauses(playing: Bool = false, buffering: Bool = false, active: Bool = false,
                        loadingBook: Bool = false, error: Bool = false, reconnecting: Bool = false) -> Bool {
        AudioPlayerService.buttonPauses(isPlaying: playing, isBuffering: buffering, isActiveSession: active,
                                        isLoadingBook: loadingBook, hasError: error, reconnectPending: reconnecting)
    }

    func testPlayingShowsPause() {
        XCTAssertTrue(pauses(playing: true, active: true))
    }

    func testConnectingShowsPause() {
        XCTAssertTrue(pauses(buffering: true, active: true), "opening/buffering a stream")
        XCTAssertTrue(pauses(buffering: true), "play() debounce or a reconnect probe: the start is still pending")
        XCTAssertTrue(pauses(loadingBook: true), "an audiobook session is loading")
        XCTAssertTrue(pauses(active: true), "the session is starting; a tap already paused here")
        XCTAssertTrue(pauses(reconnecting: true), "a reconnect waiting for other audio to finish")
    }

    func testAPendingRetryShowsPauseEvenWithAnError() {
        XCTAssertTrue(pauses(active: true, error: true, reconnecting: true))
        XCTAssertTrue(pauses(buffering: true, active: true, error: true))
    }

    func testPausedIdleEndedAndErrorShowPlay() {
        XCTAssertFalse(pauses(), "paused, stopped, idle, ended radio: nothing is active")
        XCTAssertFalse(pauses(active: true, error: true), "an error leaves the session active with nothing pending")
        XCTAssertFalse(pauses(error: true))
    }
}
