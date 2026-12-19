import XCTest
@testable import AdagioStream

/// The state table of docs/design/ios-now-playing-widget.md §2, and what may
/// reach the App Group (AC6, AC8).
final class NowPlayingSnapshotTests: XCTestCase {
    private func make(_ title: String? = "BBC Radio 4", playing: Bool = false, buffering: Bool = false,
                      error: String? = nil) -> NowPlayingSnapshot {
        NowPlayingSnapshot.make(title: title, isPlaying: playing, isBuffering: buffering, error: error, artwork: nil)
    }

    private func check(_ snapshot: NowPlayingSnapshot, _ title: String, _ status: String, pauseButton: Bool, line: UInt = #line) {
        XCTAssertEqual(snapshot.displayTitle, title, line: line)
        XCTAssertEqual(snapshot.status, status, line: line)
        XCTAssertEqual(snapshot.isPlaying, pauseButton, line: line)
    }

    // MARK: State table

    func testNeverPlayedOrStopped() {
        check(make(nil), "Not Playing", "", pauseButton: false)
        // stop() leaves the last error behind.
        check(make(nil, error: "Stream playback error"), "Not Playing", "", pauseButton: false)
        XCTAssertEqual(make(nil), .notPlaying)
    }

    func testPlaying() { check(make(playing: true), "BBC Radio 4", "Playing", pauseButton: true) }

    func testPaused() { check(make(), "BBC Radio 4", "Paused", pauseButton: false) }

    func testBuffering() { check(make(buffering: true), "BBC Radio 4", "Buffering...", pauseButton: false) }

    func testErrorAndOffline() {
        let offline = "Unable to connect — check your network connection."
        check(make(error: offline), "BBC Radio 4", offline, pauseButton: false)
        check(make(buffering: true, error: offline), "BBC Radio 4", offline, pauseButton: false)
    }

    // MARK: VoiceOver

    func testSpokenText() {
        XCTAssertEqual(make(playing: true).spokenText, "Now Playing, BBC Radio 4, Playing")
        XCTAssertEqual(make(nil).spokenText, "Not Playing")
    }

    // MARK: Nothing sensitive

    func testAddressesAndLoginsAreRemoved() {
        check(make("http://bob:hunter2@tv.example:8080/live/bob/hunter2/7.ts", playing: true), "Adagio Stream", "Playing", pauseButton: true)
        check(make("Jazz http://tv.example/a?token=abc", playing: true), "Jazz", "Playing", pauseButton: true)
        check(make("bob:hunter2@tv.example", playing: true), "Adagio Stream", "Playing", pauseButton: true)
        check(make(error: "No answer from https://tv.example/a?t=abc today"), "BBC Radio 4", "No answer from today", pauseButton: false)
        // Ordinary names stay as they are.
        check(make("24/7: Rock @ Night", playing: true), "24/7: Rock @ Night", "Playing", pauseButton: true)
    }

    // MARK: File

    func testFileRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("snapshot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        var snapshot = make(playing: true)
        snapshot.artwork = Data([1, 2, 3])
        try snapshot.save(to: url)
        XCTAssertEqual(NowPlayingSnapshot.load(from: url), snapshot)
        XCTAssertNil(NowPlayingSnapshot.load(from: nil))
    }

    func testFileIsReadableWhileLockedAfterTheFirstUnlock() {
        XCTAssertTrue(NowPlayingSnapshot.writingOptions.contains(.completeFileProtectionUntilFirstUserAuthentication))
        XCTAssertTrue(NowPlayingSnapshot.writingOptions.contains(.atomic))
    }
}
