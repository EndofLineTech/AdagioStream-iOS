#if os(iOS)
import XCTest
@testable import AdagioStream

/// beads_mobilemusic-ba2o: an item that can't be opened, on the real
/// AudioPlayerService with libVLC. Once it has failed the spinner stops for good,
/// the error stays, Play/Pause and the lock screen show Play, and the queue
/// doesn't move on (parity-fu3, as Android's PlaybackContract.terminalEventAction).
@MainActor
final class UnopenableItemPlayerTests: XCTestCase {
    private let service = AudioPlayerService.shared
    private var speaker: TestSpeaker!
    private var server: LocalStreamServer!

    override func setUp() async throws {
        service.stopFromUser()
        service.audiobookSession = nil
        service.retirePlayer()
        service.lastTeardownTime = .distantPast
        service.otherAudioPlayingOverride = false
        speaker = TestSpeaker()
        // Paths say what goes wrong: a refusal, a server error, or what isn't audio.
        server = LocalStreamServer { connection in
            let path = connection.request.path
            if path.contains("404") { return _ = connection.head("404 Not Found", ["Content-Length: 0"]) }
            if path.contains("500") { return _ = connection.head("500 Internal Server Error", ["Content-Length: 0"]) }
            if path.contains("garbage") {
                return connection.reply(Data((0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 7919) }), type: "audio/mpeg")
            }
            connection.head("404 Not Found", ["Content-Length: 0"])
        }
    }

    override func tearDown() async throws {
        service.stopFromUser()
        service.releaseReconnectGuard()
        service.error = nil
        service.otherAudioPlayingOverride = nil
        speaker?.close()
        server?.stop()
    }

    private func wait(_ timeout: TimeInterval, line: UInt = #line, until done: () -> Bool) async throws {
        var left = timeout
        while !done(), left > 0 {
            let start = Date()
            try await Task.sleep(nanoseconds: 20_000_000)
            left -= min(Date().timeIntervalSince(start), 0.1)
        }
        XCTAssertTrue(done(), "timed out; error=\(service.error ?? "none") buffering=\(service.isBuffering) player=\(service.mediaPlayer.state.rawValue)", line: line)
    }

    /// Failed, and still so a few seconds on: libVLC's later .stopped mustn't bring the spinner back.
    private func assertFailed(_ message: String, line: UInt = #line) async throws {
        try await wait(10, line: line) { service.error != nil }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertEqual(service.error, message, line: line)
        XCTAssertFalse(service.isBuffering, "the spinner must stop", line: line)
        XCTAssertFalse(service.isPlaying, line: line)
        XCTAssertFalse(service.buttonPauses, "Play, on the app, the lock screen and CarPlay", line: line)
        XCTAssertFalse(service.isActiveSession, line: line)
    }

    private func playTrack(_ id: String) {
        let api = NavidromeAPI(host: server.url(""), username: "u", password: "p")
        service.setQueue([makeTrack(id: id, title: id), makeTrack(id: "next", title: "Next")], startIndex: 0, via: api)
    }

    func testASongThatIsRefusedStopsTheSpinner() async throws {
        playTrack("404")
        try await assertFailed(AudioPlayerService.neverPlayedMessage)
        XCTAssertEqual(service.currentTrack?.id, "404", "doesn't move on")
    }

    func testASongTheServerFailsStopsTheSpinner() async throws {
        playTrack("500")
        try await assertFailed(AudioPlayerService.neverPlayedMessage)
        XCTAssertEqual(service.currentTrack?.id, "500")
    }

    func testASongThatIsNotAudioStopsTheSpinner() async throws {
        playTrack("garbage")
        try await assertFailed(AudioPlayerService.neverPlayedMessage)
        XCTAssertEqual(service.currentTrack?.id, "garbage")
    }

    private func openBook(_ path: String) {
        let host = server.url("")
        let auth = AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: "pid",
                                      loadTokens: { _ in .init(accessToken: "t", refreshToken: "t") }, saveTokens: { _, _ in }, clearTokens: { _ in })
        let file = AudiobookTimeline.File(index: 0, startOffset: 0, duration: 14.04, contentPath: path)
        let timeline = AudiobookTimeline(files: [file], chapters: [])
        let book = Audiobook(id: "b", libraryItemId: "ba2o", libraryId: "L", title: "Book", updatedAt: 0)
        service.audiobookSession = AudiobookSession(book: book, sessionID: "open", timeline: timeline,
                                                    api: AudiobookshelfAPI(host: host, auth: auth),
                                                    startFile: file, startGlobalTime: 0, isOffline: false, kind: .book)
        service.currentAudiobook = book
        service.audiobookDuration = timeline.totalDuration
        service.loadAudiobookFile(file, fileOffset: 0)
    }

    func testABookFileThatIsRefusedStopsTheSpinner() async throws {
        openBook("/404")
        try await assertFailed(AudioPlayerService.neverPlayedMessage)
    }

    func testABookFileThatIsNotAudioStopsTheSpinner() async throws {
        openBook("/garbage")
        try await assertFailed(AudioPlayerService.neverPlayedMessage)
    }
}
#endif
