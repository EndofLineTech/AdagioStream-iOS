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

    // MARK: - Hold time limit

    func testPollHoldPersistsWithinLimit() async {
        let service = await tuned(nonMusic: true, responses: [[segment("show")], [], []])
        now += SXMMetadataService.adHoldLimit - 60
        await poll(service)
        XCTAssertEqual(service.currentTrack, segment("show"))
    }

    func testPollHoldClearsOnceLimitPasses() async {
        let service = await tuned(nonMusic: true, responses: [[segment("show")], [], []])
        now += SXMMetadataService.adHoldLimit - 60
        await poll(service)
        now += 120
        await poll(service)
        XCTAssertNil(service.currentTrack, "idle Perm after a game must not hold the final score forever")
    }

    /// A displayable cut with no artist and no title yields no track, so it is
    /// treated like an ad cut and holds the last segment within the limit.
    func testEmptyDisplayableCutHoldsWithinLimit() async {
        let empty = STLStation(id: "andy-id", name: "Radio Andy", artist: " ", title: "",
                               album: nil, cutType: "talk", artworkURL: nil)
        XCTAssertTrue(empty.isDisplayable)
        let cut = SXMMetadataService.stlTrack(from: empty, history: [], now: now)
        XCTAssertNil(cut)
        let service = await tuned(nonMusic: true, responses: [[segment("show")], cut.map { [$0] } ?? []])
        now += 60
        await poll(service)
        XCTAssertEqual(service.currentTrack, segment("show"))
    }

    func testFeedHoldPersistsWithinLimitThenClears() async {
        let service = feedService(feeds: [["andy-id": segment("show")], [:], [:]])
        await fetchFeed(service)
        now += SXMMetadataService.adHoldLimit - 60
        await fetchFeed(service)
        XCTAssertEqual(service.feedTracks, ["c1": segment("show")])
        now += 120
        await fetchFeed(service)
        XCTAssertEqual(service.feedTracks, [:])
    }

    func testFeedRowFromBeforeLongBackgroundGapIsNotHeld() async {
        let service = feedService(feeds: [["andy-id": segment("final score")], [:]])
        await fetchFeed(service)
        now += 8 * 3600  // overnight in the background; feedTracks is not cleared
        await fetchFeed(service)
        XCTAssertEqual(service.feedTracks, [:])
    }

    /// The poll refreshing lastRealSeen while the list is hidden must not let
    /// the feed resurrect its own hours-old row (beads_mobilemusic-fhj).
    func testFeedDoesNotHoldStaleRowRefreshedOnlyByPoll() async {
        let service = await tuned(nonMusic: true, responses: [[segment("a")], [segment("b")], [segment("c")]])
        var feeds: [[String: SXMTrack]] = [["andy-id": segment("final score")], [:]]
        service.feedFetcher = { feeds.removeFirst() }
        await fetchFeed(service)
        now += 3600
        await poll(service)
        now += 3600
        await poll(service)
        await fetchFeed(service)
        XCTAssertNil(service.feedTracks["c1"])
    }

    func testFeedHoldsRowWhoseOwnLastSeenIsWithinLimit() async {
        let service = await tuned(nonMusic: true, responses: [[segment("a")], [segment("b")]])
        var feeds: [[String: SXMTrack]] = [["andy-id": segment("show")], [:]]
        service.feedFetcher = { feeds.removeFirst() }
        await fetchFeed(service)
        now += SXMMetadataService.adHoldLimit - 60
        await poll(service)
        await fetchFeed(service)
        XCTAssertEqual(service.feedTracks["c1"], segment("show"))
    }

    func testPollUpdatesLastRealSeenWhileDisplaySuspended() async {
        let service = await tuned(nonMusic: true, responses: [[segment("a")], [segment("b")]])
        service.suspendForTimeShift()
        now += 600
        await poll(service)
        XCTAssertEqual(service.lastRealSeen["andy-id"], now)
    }

    // MARK: - Feed staleness (beads_mobilemusic-e2k)

    func testFeedRestartDropsRowsStaleAfterLongStop() async {
        let service = feedService(feeds: [["andy-id": segment("final score")], nil])
        await fetchFeed(service)
        now += 2 * 3600
        service.setFeedPollingEnabled(true)  // first fetch not yet landed
        XCTAssertEqual(service.feedTracks, [:])
        await service.feedTask?.value
        service.setFeedPollingEnabled(false)
    }

    func testFeedFailurePastLimitDropsRows() async {
        let service = feedService(feeds: [["andy-id": segment("show")], nil])
        await fetchFeed(service)
        service.setFeedPollingEnabled(true)
        now += SXMMetadataService.adHoldLimit + 60  // failure lands after the limit
        await service.feedTask?.value
        service.setFeedPollingEnabled(false)
        XCTAssertEqual(service.feedTracks, [:])
    }

    func testSingleFeedFailureWithinLimitKeepsRows() async {
        let service = feedService(feeds: [["andy-id": segment("show")], nil])
        await fetchFeed(service)
        now += 30
        await fetchFeed(service)
        XCTAssertEqual(service.feedTracks, ["c1": segment("show")])
    }

    // MARK: - Wiring

    func testCatalogFetchCapturesNonMusicIDsAndSourceSwitchClears() async {
        let defaults = UserDefaults.standard
        let key = SXMMetadataSource.defaultsKey
        let oldValue = defaults.object(forKey: key)
        defer {
            if let oldValue { defaults.set(oldValue, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        defaults.set(SXMMetadataSource.stellartunerlog.rawValue, forKey: key)

        let service = SXMMetadataService()
        service.clock = { [unowned self] in self.now }
        service.stationListData = { _ in
            Data("""
            { "channels": {
              "andy-id": { "id": "andy-id", "name": "Radio Andy", "channel_content_type": "non-music" },
              "8206": { "id": "8206", "name": "90s on 9", "channel_content_type": "music", "primary_genre": "Pop" }
            } }
            """.utf8)
        }
        service.trackFetcher = { _ in [self.segment("show")] }
        service.matchChannels([channel()], selectedGroupNames: ["SXM"], sortPrefixes: [])
        await service.matchTask?.value
        XCTAssertEqual(service.nonMusicSTLIDs, ["andy-id"])
        service.channelChanged(to: channel())
        await service.trackTask?.value
        XCTAssertNotNil(service.lastRealSeen["andy-id"])

        service.stationListFetcher = { [] }
        defaults.set(SXMMetadataSource.xmplaylist.rawValue, forKey: key)
        service.sourceChanged()
        XCTAssertEqual(service.nonMusicSTLIDs, [])
        XCTAssertEqual(service.lastRealSeen, [:])
        await service.matchTask?.value
        service.stopPolling()
    }

    // MARK: - Helpers

    private var now = Date(timeIntervalSince1970: 1_000_000)

    private func feedService(feeds: [[String: SXMTrack]?]) -> SXMMetadataService {
        let service = SXMMetadataService()
        var queue = feeds
        service.clock = { [unowned self] in self.now }
        service.stationListFetcher = { [(name: "Radio Andy", identifier: "andy-id")] }
        service.nonMusicSTLIDs = ["andy-id"]
        service.feedFetcher = { queue.removeFirst() }
        service.matchChannels([channel()], selectedGroupNames: ["SXM"], sortPrefixes: [])
        return service
    }

    private func fetchFeed(_ service: SXMMetadataService) async {
        await service.matchTask?.value
        service.setFeedPollingEnabled(true)
        await service.feedTask?.value
        service.setFeedPollingEnabled(false)
    }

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
        service.clock = { [unowned self] in self.now }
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
