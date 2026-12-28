// PlayReopensLastPlayedTests.swift
//
// beads_mobilemusic-d97g (parity-c2a): Play with nothing loaded — lock screen,
// Control Center, headphones, CarPlay, Siri — reopens the last-played item, as
// Android's onPlaybackResumption (ResumptionPolicy.resolve, resumeUnasked).

#if os(iOS)
import XCTest
@testable import AdagioStream

@MainActor
final class PlayReopensLastPlayedTests: XCTestCase {

    private let service = AudioPlayerService.shared
    private let channel = Channel(id: "a", name: "A", streamURL: URL(string: "http://example.com/a")!)

    override func setUp() async throws {
        service.stop()
        service.audiobookSession = nil
        service.heldChoice = nil
        service.reopenLastHook = nil
    }

    override func tearDown() async throws {
        service.reopenLastHook = nil
        service.stop()
    }

    // MARK: - What is reopened (Android ResumptionPolicy.resolve)

    private func target(_ item: LastPlayedItem?, legacy: String? = nil, found: Bool = true,
                        books: Bool = true, music: Bool = true) -> LastPlayedTarget? {
        AudioPlayerService.lastPlayedTarget(item, legacyChannelID: legacy,
                                            channel: { id, _ in found && id == "a" ? self.channel : nil },
                                            hasAudiobookshelf: books, hasSubsonic: music)
    }

    func testEachKindOfItemIsReopened() {
        XCTAssertEqual(target(.channel(id: "a", providerName: "P")), .channel(channel))
        XCTAssertEqual(target(.audiobook(id: "b")), .audiobook(id: "b"))
        XCTAssertEqual(target(.podcastEpisode(showId: "s", episodeId: "e")), .podcastEpisode(showId: "s", episodeId: "e"))
        XCTAssertEqual(target(.libraryTrack(id: "t", albumId: "al")), .libraryTrack(id: "t", albumId: "al"))
    }

    func testAGoneChannelOrAccountIsNothing() {
        XCTAssertNil(target(.channel(id: "a", providerName: "P"), found: false), "the channel is gone")
        XCTAssertNil(target(.audiobook(id: "b"), books: false), "no Audiobookshelf account")
        XCTAssertNil(target(.podcastEpisode(showId: "s", episodeId: "e"), books: false))
        XCTAssertNil(target(.libraryTrack(id: "t", albumId: "al"), music: false), "no Subsonic account")
    }

    func testNothingPlayedIsNothingAndAnOlderRecordIsAChannel() {
        XCTAssertNil(target(nil))
        XCTAssertEqual(target(nil, legacy: "a"), .channel(channel), "saved before LastPlayedItem")
        XCTAssertNil(target(nil, legacy: "a", found: false))
    }

    // MARK: - A finished item starts nothing (Android Request.isOver, parity-t68.66)

    func testAFinishedItemThatNobodyTappedStartsNothing() {
        XCTAssertTrue(AudioPlayerService.isOver(unasked: true, place: 995, total: 1000))
        XCTAssertFalse(AudioPlayerService.isOver(unasked: true, place: 500, total: 1000))
        XCTAssertFalse(AudioPlayerService.isOver(unasked: true, place: nil, total: 1000), "no place: from the start")
        XCTAssertFalse(AudioPlayerService.isOver(unasked: true, place: 995, total: 0), "an unknown length")
        XCTAssertFalse(AudioPlayerService.isOver(unasked: false, place: 995, total: 1000), "a tap starts it over")
    }

    // MARK: - Only an explicit Play reopens

    func testPlayWithNothingLoadedReopensTheLastItem() {
        var reopened = 0
        service.reopenLastHook = { reopened += 1 }
        service.playPressed()
        XCTAssertEqual(reopened, 1)
    }

    func testAResumeOfItsOwnReopensNothing() {
        var reopened = 0
        service.reopenLastHook = { reopened += 1 }
        service.resume()  // an interruption's end, a reconnect
        XCTAssertEqual(reopened, 0, "no playback starts by itself")
    }

    func testPlayWithSomethingLoadedResumesThatInstead() {
        var reopened = 0, opened = 0
        service.reopenLastHook = { reopened += 1 }
        let accountExists = service.accountExists
        defer { service.accountExists = accountExists }
        service.accountExists = { _ in true }
        service.heldChoice = .init(account: "x") { opened += 1 }  // a book its pause held
        service.playPressed()
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(reopened, 0)
    }
}
#endif
