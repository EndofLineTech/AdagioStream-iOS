// CarPlay channel search (beads_mobilemusic-4ie2): the filter, the group that
// next/previous follow, and the order in which searches answer.

import XCTest
@testable import AdagioStream

final class CarPlayChannelSearchTests: XCTestCase {

    private let url = URL(string: "http://example.com/stream")!

    private func channel(_ id: String, _ name: String, group: String = "Music", playlist: String? = nil) -> Channel {
        Channel(
            id: id, name: name, streamURL: url, group: group,
            providerName: playlist ?? "Account", isCustomPlaylist: playlist != nil
        )
    }

    private func names(_ text: String, _ channels: [Channel], limit: Int = 100) -> [String] {
        let found: [Channel] = CarPlayChannelSearch.results(for: text, in: channels, limit: limit)
        return found.map(\.name)
    }

    // MARK: - Filter

    func testMatchesAnyPartOfTheNameInAnyCase() {
        let channels: [Channel] = [channel("1", "Classic Rock"), channel("2", "Jazz"), channel("3", "ROCKET FM")]
        XCTAssertEqual(names("rOcK", channels), ["Classic Rock", "ROCKET FM"])
        XCTAssertEqual(names("sic r", channels), ["Classic Rock"])
    }

    func testNoMatchIsEmpty() {
        XCTAssertEqual(names("zzz", [channel("1", "Jazz")]), [])
        XCTAssertEqual(names("jazz", []), [])
    }

    func testEmptyTextOrOnlySpacesFindsNothing() {
        let channels: [Channel] = [channel("1", "Smooth Jazz")]
        XCTAssertEqual(names("", channels), [])
        XCTAssertEqual(names(" \n ", channels), [])
    }

    func testSpacesAroundTheTextAreIgnored() {
        XCTAssertEqual(names(" jazz ", [channel("1", "Smooth Jazz")]), ["Smooth Jazz"])
    }

    func testSameChannelInAnAccountAndAPlaylistIsListedTwice() {
        let channels: [Channel] = [channel("1", "Jazz"), channel("2", "Jazz", group: "Mine", playlist: "Custom")]
        let found: [Channel] = CarPlayChannelSearch.results(for: "jazz", in: channels, limit: 10)
        XCTAssertEqual(found.map(\.id), ["1", "2"])
    }

    func testNeverExceedsTheLimit() {
        let channels: [Channel] = (0..<50).map { channel("\($0)", "Rock \($0)") }
        XCTAssertEqual(names("rock", channels, limit: 3), ["Rock 0", "Rock 1", "Rock 2"])
        XCTAssertEqual(names("rock", channels, limit: 0), [])
    }

    // MARK: - Next and previous

    func testNextMovesWithinTheChannelsOwnGroup() {
        let channels: [Channel] = [
            channel("1", "Rock A", group: "Rock"), channel("2", "Rock news", group: "News"), channel("3", "Hits", group: "Rock")
        ]
        let group: [Channel] = CarPlayChannelSearch.ownGroup(of: channels[0], in: channels)
        XCTAssertEqual(group.map(\.id), ["1", "3"])
    }

    func testNextFromACustomEntryStaysInItsPlaylistGroup() {
        let channels: [Channel] = [
            channel("1", "Account", group: "Rock"),
            channel("2", "Mine A", group: "Rock", playlist: "Mine"),
            channel("3", "Other", group: "Rock", playlist: "Other"),
            channel("4", "Mine B", group: "Rock", playlist: "Mine")
        ]
        let group: [Channel] = CarPlayChannelSearch.ownGroup(of: channels[1], in: channels)
        XCTAssertEqual(group.map(\.id), ["2", "4"])
    }

    // MARK: - Answers while typing

    /// Every keystroke gets exactly one answer, in order, and only the last has results.
    @MainActor
    func testFastTypingAnswersEachSearchOnceAndDropsOldResults() async {
        let channels: [Channel] = (0..<20_000).map { channel("\($0)", "Rock \($0)") }
        let search = CarPlayChannelSearch()
        let done = expectation(description: "every search answered")
        done.expectedFulfillmentCount = 3
        done.assertForOverFulfill = true
        var answers: [String] = []
        for text in ["Rock 1", "Rock 19", "Rock 19999"] {
            search.search(text, in: channels, limit: 5) { found in
                answers.append("\(text): \(found.count)")
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 10)
        XCTAssertEqual(answers, ["Rock 1: 0", "Rock 19: 0", "Rock 19999: 1"])
    }

    /// The first filter is already running, off the main thread, when the next text arrives.
    @MainActor
    func testSearchReplacedWhileRunningNeverAnswersLast() async {
        let channels: [Channel] = (0..<20_000).map { channel("\($0)", "Rock \($0)") }
        let search = CarPlayChannelSearch()
        let done = expectation(description: "both answered")
        done.expectedFulfillmentCount = 2
        done.assertForOverFulfill = true
        var answers: [String] = []
        search.search("nothing", in: channels, limit: 5) { _ in
            answers.append("old")
            done.fulfill()
        }
        await Task.yield()
        search.search("Rock 7", in: channels, limit: 5) { found in
            answers.append("new \(found.count)")
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 10)
        XCTAssertEqual(answers, ["old", "new 5"])
    }

    @MainActor
    func testSearchAfterAFinishedOneIsAnswered() async {
        let channels: [Channel] = [channel("1", "Jazz")]
        let search = CarPlayChannelSearch()
        for text in ["ja", "jaz"] {
            let found: [Channel] = await withCheckedContinuation { continuation in
                search.search(text, in: channels, limit: 5) { continuation.resume(returning: $0) }
            }
            XCTAssertEqual(found.map(\.name), ["Jazz"])
        }
    }
}
