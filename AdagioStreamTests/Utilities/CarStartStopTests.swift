#if os(iOS)
import XCTest
@testable import AdagioStream

/// beads_mobilemusic-vk0a (PO, as Android szp5): leaving the car stops all playback.
@MainActor
final class CarStartStopTests: XCTestCase {
    private let player = AudioPlayerService.shared
    private let station = Channel(id: "a", name: "A", streamURL: URL(string: "http://127.0.0.1:9/a")!, providerName: "P")

    override func setUp() async throws {
        player.stopFromUser()
    }

    override func tearDown() {
        player.stopFromUser()
        player.audiobookSession = nil
    }

    func testLeavingTheCarStopsAllPlaybackPausedOrNot() {
        for paused in [false, true] {
            player.play(channel: station)
            if paused { player.pause() }
            XCTAssertNotNil(player.currentChannel)
            CarPlaySceneDelegate().leaveCar()
            XCTAssertNil(player.currentChannel, paused ? "paused radio" : "playing radio")
            XCTAssertFalse(player.hasActivePlayback)
        }
        let host = URL(string: "https://abs.example")!
        let auth = AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: "vk0a",
                                      loadTokens: { _ in nil }, saveTokens: { _, _ in }, clearTokens: { _ in })
        let file = AudiobookTimeline.File(index: 0, startOffset: 0, duration: 100, contentPath: "/b")
        player.audiobookSession = AudiobookSession(
            book: Audiobook(id: "b", libraryItemId: "b", libraryId: "l", title: "Book", updatedAt: 0), sessionID: "s",
            timeline: AudiobookTimeline(files: [file]), api: AudiobookshelfAPI(host: host, auth: auth),
            startFile: file, startGlobalTime: 0, isOffline: true
        )
        CarPlaySceneDelegate().leaveCar()
        XCTAssertNil(player.audiobookSession, "a book")
    }
}
#endif
