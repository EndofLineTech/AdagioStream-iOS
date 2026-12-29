import XCTest
@testable import AdagioStream

// Podcast E2 / 72i.3 — variable playback speed. Supersedes bead alr (no
// separate audiobook-speed work needed; this covers both audiobooks and
// podcasts). Clamping is pure; persistence is a direct UserDefaults
// round-trip — no I/O mocking needed.

@MainActor
final class PlaybackRateTests: XCTestCase {

    override func tearDown() {
        // Leave UserDefaults as found for other tests/launches.
        AudioPlayerService.playbackRate = AudioPlayerService.defaultPlaybackRate
        super.tearDown()
    }

    // MARK: - Clamping

    func testClampLeavesValidRateUnchanged() {
        XCTAssertEqual(AudioPlayerService.clampPlaybackRate(1.5), 1.5)
    }

    func testClampFloorsBelowMinimum() {
        XCTAssertEqual(AudioPlayerService.clampPlaybackRate(0.1), 0.5)
    }

    func testClampCeilsAboveMaximum() {
        XCTAssertEqual(AudioPlayerService.clampPlaybackRate(10.0), 3.0)
    }

    func testClampAtExactBoundsIsUnchanged() {
        XCTAssertEqual(AudioPlayerService.clampPlaybackRate(0.5), 0.5)
        XCTAssertEqual(AudioPlayerService.clampPlaybackRate(3.0), 3.0)
    }

    // MARK: - Persistence round-trip

    func testSetThenReadRoundTrips() {
        AudioPlayerService.playbackRate = 1.75
        XCTAssertEqual(AudioPlayerService.playbackRate, 1.75)
    }

    func testDefaultIsOneWhenUnset() {
        UserDefaults.standard.removeObject(forKey: "abs.playbackRate")
        XCTAssertEqual(AudioPlayerService.playbackRate, 1.0)
    }

    func testStoredValueIsClampedOnWrite() {
        // Setter clamps before persisting, so an out-of-range value can never
        // round-trip back out unclamped.
        AudioPlayerService.playbackRate = 5.0
        XCTAssertEqual(AudioPlayerService.playbackRate, 3.0)
        AudioPlayerService.playbackRate = -1.0
        XCTAssertEqual(AudioPlayerService.playbackRate, 0.5)
    }

    // MARK: - CarPlay speed button (parity-8ce): next step, wrapping, as Android's cycleSpeed

    func testNextPlaybackRateStepsThroughTheMenuAndWraps() {
        XCTAssertEqual(AudioPlayerService.nextPlaybackRate(after: 1.0), 1.25)
        XCTAssertEqual(AudioPlayerService.nextPlaybackRate(after: 2.0), 3.0)
        XCTAssertEqual(AudioPlayerService.nextPlaybackRate(after: 3.0), 0.75)
    }

    func testNextPlaybackRateFromAnOffMenuRateStartsAtTheFirstStep() {
        XCTAssertEqual(AudioPlayerService.nextPlaybackRate(after: 0.5), 0.75)
    }

    // MARK: - Book status line (parity-1yf): a message takes the author's line while it shows

    func testAudiobookStatusLineIsTheAuthorWithNoMessage() {
        XCTAssertEqual(AudioPlayerService.audiobookStatusLine(error: nil, startsAfterCall: false, author: "Le Guin"), "Le Guin")
        XCTAssertEqual(AudioPlayerService.audiobookStatusLine(error: nil, startsAfterCall: false, author: nil), "")
    }

    func testAudiobookStatusLineShowsTheMessageInsteadOfTheAuthor() {
        let lost = "The connection was lost. Press Play to go on from here."
        XCTAssertEqual(AudioPlayerService.audiobookStatusLine(error: lost, startsAfterCall: false, author: "Le Guin"), lost)
        XCTAssertEqual(AudioPlayerService.audiobookStatusLine(error: nil, startsAfterCall: true, author: "Le Guin"),
                       AudioPlayerService.startsAfterCallText)
        // As the mini player: an error outranks "Starts after your call".
        XCTAssertEqual(AudioPlayerService.audiobookStatusLine(error: lost, startsAfterCall: true, author: "Le Guin"), lost)
    }
}
