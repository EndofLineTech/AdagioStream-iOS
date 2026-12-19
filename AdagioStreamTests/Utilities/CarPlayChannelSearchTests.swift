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
        let group: [Channel] = CarPlayChannelSearch.ownGroup(of: channels[0], in: channels, searched: channels)
        XCTAssertEqual(group.map(\.id), ["1", "3"])
    }

    func testNextFromACustomEntryStaysInItsPlaylistGroup() {
        let channels: [Channel] = [
            channel("1", "Account", group: "Rock"),
            channel("2", "Mine A", group: "Rock", playlist: "Mine"),
            channel("3", "Other", group: "Rock", playlist: "Other"),
            channel("4", "Mine B", group: "Rock", playlist: "Mine")
        ]
        let group: [Channel] = CarPlayChannelSearch.ownGroup(of: channels[1], in: channels, searched: channels)
        XCTAssertEqual(group.map(\.id), ["2", "4"])
    }

    /// Chosen after a reload dropped it: next and previous use the channels that were searched.
    func testNextFromAChannelThatIsGoneUsesTheSearchedChannels() {
        let searched: [Channel] = [channel("1", "A"), channel("2", "B"), channel("3", "C", group: "News")]
        let now: [Channel] = [channel("2", "B"), channel("3", "C", group: "News")]
        let group: [Channel] = CarPlayChannelSearch.ownGroup(of: searched[0], in: now, searched: searched)
        XCTAssertEqual(group.map(\.id), ["1", "2"])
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
            search.search(text, in: channels, limit: 5, loadLogo: noLogo) { found, _ in
                answers.append("\(text): \(found.count)")
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 30)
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
        search.search("nothing", in: channels, limit: 5, loadLogo: noLogo) { _, _ in
            answers.append("old")
            done.fulfill()
        }
        await Task.yield()
        search.search("Rock 7", in: channels, limit: 5, loadLogo: noLogo) { found, _ in
            answers.append("new \(found.count)")
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 30)
        XCTAssertEqual(answers, ["old", "new 5"])
    }

    @MainActor
    func testSearchAfterAFinishedOneIsAnswered() async {
        let channels: [Channel] = [channel("1", "Jazz")]
        let search = CarPlayChannelSearch()
        for text in ["ja", "jaz"] {
            let found: [Channel] = await withCheckedContinuation { continuation in
                search.search(text, in: channels, limit: 5, loadLogo: noLogo) { found, _ in continuation.resume(returning: found) }
            }
            XCTAssertEqual(found.map(\.name), ["Jazz"])
        }
    }

    /// CarPlay disconnects while a search runs: it is still answered, once.
    @MainActor
    func testReleasingTheSearchStillAnswersOnce() async {
        let channels: [Channel] = [channel("1", "Jazz")]
        var search: CarPlayChannelSearch? = CarPlayChannelSearch()
        let done = expectation(description: "answered")
        done.assertForOverFulfill = true
        search?.search("jazz", in: channels, limit: 5, loadLogo: noLogo) { _, _ in done.fulfill() }
        search = nil
        await fulfillment(of: [done], timeout: 30)
        // Time for a second answer to show up.
        try? await Task.sleep(nanoseconds: 400_000_000)
    }

    // MARK: - Logos

    private let noLogo: @Sendable (URL) async -> String? = { _ in nil }

    private func withLogo(_ index: Int) -> Channel {
        Channel(id: "\(index)", name: "Rock \(index)", streamURL: url, logoURL: logoURL(index), group: "Music")
    }

    private func logoURL(_ index: Int) -> URL { URL(string: "http://example.com/logo/\(index)")! }

    /// Up to 30 s: a busy machine can take seconds for one answer.
    @MainActor
    private func waitUntil(_ condition: @Sendable () async -> Bool) async {
        for _ in 0..<3000 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// The first logo is cached; the second can't arrive until the search has been answered.
    @MainActor
    func testASlowLogoDoesNotHoldUpTheAnswerOrTheCachedOnes() async {
        let channels: [Channel] = [withLogo(0), withLogo(1)]
        let search = CarPlayChannelSearch(logoWait: .seconds(3))
        let log = LogoLog()
        let (answered, signal) = AsyncStream<Void>.makeStream()
        let logos: [URL: String] = await withCheckedContinuation { continuation in
            search.search("rock", in: channels, limit: 5, loadLogo: { url in
                if url.lastPathComponent == "1" {
                    for await _ in answered {}
                }
                await log.finished(url, cancelled: Task.isCancelled)
                return url.lastPathComponent
            }, completion: { _, logos in continuation.resume(returning: logos) })
        }
        XCTAssertEqual(logos, [logoURL(0): "0"])
        signal.finish()
        // The late one still finishes, so it is cached for the next keystroke.
        await waitUntil { await log.completed.count == 2 }
        let completed: [String] = await log.completed
        XCTAssertEqual(completed, ["0", "1"])
    }

    @MainActor
    func testOnlyTheFirstRowsLoadLogos() async {
        let channels: [Channel] = (0..<50).map(withLogo)
        let search = CarPlayChannelSearch(logoWait: .seconds(60))
        let logos: [URL: String] = await withCheckedContinuation { continuation in
            search.search(
                "rock", in: channels, limit: 50, loadLogo: { $0.lastPathComponent },
                completion: { _, logos in continuation.resume(returning: logos) }
            )
        }
        let expected: Set<URL> = Set((0..<12).map(logoURL))
        XCTAssertEqual(Set(logos.keys), expected)
    }

    /// Replaced while it waits for logos: answered at once, without results, and its loads stop.
    @MainActor
    func testReplacingASearchCancelsItsLogos() async {
        let channels: [Channel] = [withLogo(0)]
        let search = CarPlayChannelSearch(logoWait: .seconds(60))
        let log = LogoLog()
        let done = expectation(description: "both answered")
        done.expectedFulfillmentCount = 2
        done.assertForOverFulfill = true
        var answers: [String] = []
        let slow: @Sendable (URL) async -> String? = { url in
            await log.started()
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            await log.finished(url, cancelled: Task.isCancelled)
            return nil
        }
        search.search("rock", in: channels, limit: 5, loadLogo: slow) { found, _ in
            answers.append("old \(found.count)")
            done.fulfill()
        }
        await waitUntil { await log.starts == 1 }
        search.search("rock 0", in: channels, limit: 5, loadLogo: noLogo) { found, _ in
            answers.append("new \(found.count)")
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 30)
        XCTAssertEqual(answers, ["old 0", "new 1"])
        await waitUntil { await log.cancelled.count == 1 }
        let cancelled: [String] = await log.cancelled
        XCTAssertEqual(cancelled, ["0"])
    }
}

private actor LogoLog {
    private(set) var starts = 0
    private(set) var completed: [String] = []
    private(set) var cancelled: [String] = []

    func started() { starts += 1 }

    func finished(_ url: URL, cancelled wasCancelled: Bool) {
        if wasCancelled { cancelled.append(url.lastPathComponent) } else { completed.append(url.lastPathComponent) }
    }
}
