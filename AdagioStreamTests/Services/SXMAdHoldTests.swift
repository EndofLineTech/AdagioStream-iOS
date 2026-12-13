import XCTest
@testable import AdagioStream

/// Non-music STL channels keep their last real segment through ad cuts;
/// music channels still clear (beads_mobilemusic-qz8).
@MainActor
final class SXMAdHoldTests: XCTestCase {

    // MARK: - Classification

    func testNonMusicClassificationFromCatalog() throws {
        let json = """
        { "channels": {
          "9409": { "id": "9409", "name": "Radio Andy",
                    "channel_content_type": "non-music", "primary_genre": "Entertainment" },
          "laughbreak": { "id": "laughbreak", "name": "Pure Comedy",
                    "channel_content_type": "music", "primary_genre": "Comedy" },
          "8259": { "id": "8259", "name": "SiriusXM Comedy Club",
                    "channel_content_type": "music", "primary_genre": "Canadian Talk" },
          "9392": { "id": "9392", "name": "Joel Osteen Radio",
                    "channel_content_type": "music", "primary_genre": "Entertainment" },
          "9131": { "id": "9131", "name": "BYUradio",
                    "channel_content_type": "music", "primary_genre": "More Talk" },
          "8206": { "id": "8206", "name": "90s on 9",
                    "channel_content_type": "music", "primary_genre": "Pop" },
          "9366": { "id": "9366", "name": "KIDZ BOP Radio",
                    "channel_content_type": "music", "primary_genre": "Family" },
          "bare": { "id": "bare", "name": "No Fields" }
        } }
        """
        let response = try JSONDecoder().decode(STLChannelListResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.channels.count, 8, "missing classification fields must not drop a channel")
        XCTAssertEqual(response.nonMusicIDs, ["9409", "laughbreak", "8259", "9392", "9131"])
    }

    // MARK: - Per-channel track

    func testNonMusicChannelHoldsSegmentThroughSpot() async {
        let service = await tuned(nonMusic: true, responses: [[segment("show")], []])
        await poll(service)
        XCTAssertEqual(service.currentTrack, segment("show"))
    }

    func testMusicChannelClearsDuringSpot() async {
        let service = await tuned(nonMusic: false, responses: [[segment("song")], []])
        await poll(service)
        XCTAssertNil(service.currentTrack)
    }

    func testAdOnFirstFetchShowsNothing() async {
        let service = await tuned(nonMusic: true, responses: [[]])
        XCTAssertTrue(service.isSXMChannel)
        XCTAssertNil(service.currentTrack)
    }

    func testAdThenNewSegmentShowsNewSegment() async {
        let service = await tuned(nonMusic: true, responses: [[segment("a")], [], [segment("b")]])
        await poll(service)
        await poll(service)
        XCTAssertEqual(service.currentTrack, segment("b"))
    }

    func testChannelChangeDoesNotCarrySegmentOver() async {
        let service = await tuned(nonMusic: true, responses: [[segment("andy")], []])
        let other = Channel(id: "c2", name: "ESPN Radio", streamURL: URL(string: "http://e/c2")!, group: "SXM")
        service.matchChannels([channel(), other], selectedGroupNames: ["SXM"], sortPrefixes: [])
        await service.matchTask?.value
        service.nonMusicSTLIDs = ["andy-id", "espn-id"]
        service.channelChanged(to: other)
        await service.trackTask?.value
        XCTAssertNil(service.currentTrack)
    }

    // MARK: - Feed

    func testFeedHoldsNonMusicRowAndClearsMusicRowDuringSpot() async {
        let service = SXMMetadataService()
        let music = Channel(id: "m", name: "90s on 9", streamURL: URL(string: "http://e/m")!, group: "SXM")
        service.stationListFetcher = { [(name: "Radio Andy", identifier: "andy-id"), (name: "90s on 9", identifier: "8206")] }
        service.nonMusicSTLIDs = ["andy-id"]
        var feeds: [[String: SXMTrack]] = [
            ["andy-id": segment("show"), "8206": segment("song")],
            [:]
        ]
        service.feedFetcher = { feeds.removeFirst() }
        service.matchChannels([channel(), music], selectedGroupNames: ["SXM"], sortPrefixes: [])
        await service.matchTask?.value
        service.setFeedPollingEnabled(true)
        await service.feedTask?.value
        service.setFeedPollingEnabled(false)
        service.setFeedPollingEnabled(true)
        await service.feedTask?.value
        service.setFeedPollingEnabled(false)

        XCTAssertEqual(service.feedTracks, ["c1": segment("show")])
    }

    // MARK: - Helpers

    private func channel() -> Channel {
        Channel(id: "c1", name: "Radio Andy", streamURL: URL(string: "http://e/c1")!, group: "SXM")
    }

    private func segment(_ id: String) -> SXMTrack {
        SXMTrack(id: id, title: id, artists: ["Host"], artworkURL: nil, startedAt: Date(timeIntervalSince1970: 1_000))
    }

    /// Tunes channel c1 (identifier "andy-id") and performs the first fetch.
    /// `responses` are served in order, one per fetch.
    private func tuned(nonMusic: Bool, responses: [[SXMTrack]]) async -> SXMMetadataService {
        let service = SXMMetadataService()
        var queue = responses
        service.stationListFetcher = { [(name: "Radio Andy", identifier: "andy-id"), (name: "ESPN Radio", identifier: "espn-id")] }
        service.trackFetcher = { _ in queue.isEmpty ? [] : queue.removeFirst() }
        service.matchChannels([channel()], selectedGroupNames: ["SXM"], sortPrefixes: [])
        await service.matchTask?.value
        if nonMusic { service.nonMusicSTLIDs = ["andy-id"] }
        service.channelChanged(to: channel())
        await service.trackTask?.value
        addTeardownBlock { await MainActor.run { service.stopPolling() } }
        return service
    }

    private func poll(_ service: SXMMetadataService) async {
        service.fetchCurrentTrack(deeplink: "andy-id")
        await service.trackTask?.value
    }
}
