import XCTest
@testable import AdagioStream

/// beads_mobilemusic-xvzl: short guide request, decoding and account-scoped
/// storage (merge by overlap, spec Q1 working default).
final class XtreamShortEPGTests: XCTestCase {

    override func tearDown() {
        MockURLProtocolHandler.reset()
        super.tearDown()
    }

    // MARK: - Fixtures

    private func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }

    private func listing(
        title: String, start: Any? = 1_800_000_000, end: Any? = 1_800_003_600,
        description: String? = nil
    ) -> [String: Any] {
        var d: [String: Any] = ["id": "1", "epg_id": "9", "title": title, "lang": ""]
        if let start { d["start_timestamp"] = start }
        if let end { d["stop_timestamp"] = end }
        if let description { d["description"] = description }
        return d
    }

    private func json(_ listings: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["epg_listings": listings])
    }

    private func parse(_ data: Data) -> [EPGEntry] {
        XtreamCodesAPI.parseShortEPG(data, epgKey: "ch")
    }

    // MARK: - Decoding

    func testTextAndNumberTimestampsBothAccepted() {
        let entries = parse(json([
            listing(title: b64("Text"), start: "1800000000", end: "1800003600"),
            listing(title: b64("Number"), start: 1_800_003_600, end: 1_800_007_200),
            listing(title: b64("Float"), start: 1_800_007_200.0, end: 1_800_010_800.0),
        ]))
        XCTAssertEqual(entries.map(\.title), ["Text", "Number", "Float"])
        XCTAssertEqual(entries[0].start.timeIntervalSince1970, 1_800_000_000)
        XCTAssertEqual(entries[0].channelID, "ch")
    }

    func testTitlesWithQuotePercentPlusAndAccentsDecode() {
        // Android shows these as raw base64 (its allow-list rejects ", % and +).
        for title in ["\"Quoted\" News", "100% Hits", "A+ Show", "Café Müller", "日本語"] {
            let entries = parse(json([listing(title: b64(title))]))
            XCTAssertEqual(entries.first?.title, title)
        }
    }

    func testPlainTextAndBadBase64TitlesShownAsReceived() {
        let entries = parse(json([
            listing(title: "Evening News"),
            listing(title: "Test", start: 1_800_003_600, end: 1_800_007_200),
            listing(title: "!!!notbase64", start: 1_800_007_200, end: 1_800_010_800),
            // valid base64, but the bytes are not UTF-8 text
            listing(title: Data([0xff, 0xfe, 0xfd, 0xfc]).base64EncodedString(), start: 1_800_010_800, end: 1_800_014_400),
        ]))
        XCTAssertEqual(entries.map(\.title).prefix(3), ["Evening News", "Test", "!!!notbase64"])
        XCTAssertEqual(entries.count, 4)
    }

    func testDescriptionDecodedAndBlankDropped() {
        let entries = parse(json([
            listing(title: b64("A"), description: b64("About \"A\"")),
            listing(title: b64("B"), start: 1_800_003_600, end: 1_800_007_200, description: b64("  ")),
        ]))
        XCTAssertEqual(entries[0].description, "About \"A\"")
        XCTAssertNil(entries[1].description)
    }

    func testMissingFieldsAndBadTimesAreSkipped() {
        let entries = parse(json([
            listing(title: b64("no start"), start: nil),
            listing(title: b64("no end"), end: nil),
            listing(title: b64("end before start"), start: 1_800_003_600, end: 1_800_000_000),
            listing(title: b64("zero length"), start: 1_800_000_000, end: 1_800_000_000),
            listing(title: b64("negative"), start: -5, end: 100),
            listing(title: b64("millis"), start: 1_800_000_000_000, end: 1_800_003_600_000),
            listing(title: b64("text junk"), start: "soon", end: "later"),
            listing(title: b64("two days"), start: 1_800_000_000, end: 1_800_000_000 + 3 * 86_400),
            listing(title: b64("   ")),
            listing(title: b64("kept")),
        ]))
        XCTAssertEqual(entries.map(\.title), ["kept"])
    }

    func testMalformedResponsesGiveNoEntries() {
        XCTAssertTrue(parse(Data()).isEmpty)
        XCTAssertTrue(parse(Data("not json".utf8)).isEmpty)
        XCTAssertTrue(parse(Data("[]".utf8)).isEmpty)          // panels send [] when there is no guide
        XCTAssertTrue(parse(Data(#"{"epg_listings":"x"}"#.utf8)).isEmpty)
        XCTAssertTrue(parse(Data(#"{"epg_listings":[1,"a",null]}"#.utf8)).isEmpty)
    }

    func testHugeListingIsCappedAndSorted() {
        let many = (0..<500).reversed().map {
            listing(title: b64("P\($0)"), start: 1_800_000_000 + $0 * 60, end: 1_800_000_000 + $0 * 60 + 60)
        }
        let entries = parse(json(many))
        XCTAssertEqual(entries.count, XtreamCodesAPI.maxShortEPGEntries)
        XCTAssertEqual(entries.map(\.start), entries.map(\.start).sorted())
    }

    func testOverlongTitleIsTruncated() {
        let entries = parse(json([listing(title: b64(String(repeating: "x", count: 5_000)))]))
        XCTAssertEqual(entries.first?.title.count, XtreamCodesAPI.maxShortEPGTitleLength)
    }

    // MARK: - Request

    private func api(session: URLSession? = nil) -> XtreamCodesAPI {
        XtreamCodesAPI(
            host: URL(string: "http://example.com:8080")!, username: "us er", password: "p&ss",
            session: session ?? MockURLProtocolHandler.makeSession()
        )
    }

    func testRequestIsOneShortGuideCallWithNoLimit() async throws {
        MockURLProtocolHandler.responseQueue = [.init(data: json([listing(title: b64("Now"))]))]
        let entries = try await api().getShortEPG(streamID: 42, epgKey: "ch")
        XCTAssertEqual(entries.map(\.title), ["Now"])
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.count, 1)
        let comps = URLComponents(url: MockURLProtocolHandler.capturedRequests[0].url!, resolvingAgainstBaseURL: false)!
        let q: [String: String] = Dictionary(uniqueKeysWithValues: comps.queryItems!.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(comps.path, "/player_api.php")
        XCTAssertEqual(q["action"], "get_short_epg")
        XCTAssertEqual(q["stream_id"], "42")
        XCTAssertEqual(q["username"], "us er")
        XCTAssertEqual(q["password"], "p&ss")
        XCTAssertNil(q["limit"])
    }

    func testHTTPErrorThrowsWithoutRetry() async {
        MockURLProtocolHandler.responseQueue = [.init(data: Data(), statusCode: 500)]
        do { _ = try await api().getShortEPG(streamID: 1, epgKey: "ch"); XCTFail("expected throw") } catch {}
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.count, 1)
    }

    func testOversizedResponseThrows() async {
        let big = Data(repeating: 0x20, count: XtreamCodesAPI.maxShortEPGBytes + 1)
        MockURLProtocolHandler.responseQueue = [.init(data: big)]
        do { _ = try await api().getShortEPG(streamID: 1, epgKey: "ch"); XCTFail("expected throw") } catch {}
    }

    func testErrorDescriptionNeverContainsCredentials() async {
        MockURLProtocolHandler.stubbedError = URLError(.notConnectedToInternet)
        do { _ = try await api().getShortEPG(streamID: 1, epgKey: "ch"); XCTFail("expected throw") } catch {
            XCTAssertFalse("\(error)".contains("p&ss"))
            XCTAssertFalse(error.localizedDescription.contains("p&ss"))
        }
    }

    // MARK: - Merge by overlap (Q1 default)

    private func e(_ title: String, _ start: TimeInterval, _ end: TimeInterval) -> EPGEntry {
        EPGEntry(channelID: "ch", title: title, start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end))
    }

    func testMergeKeepsUntouchedAndShortWinsOverlaps() {
        let full = [e("old1", 0, 100), e("old2", 100, 200), e("old3", 200, 300), e("old4", 300, 400)]
        let short = [e("new2", 120, 220)]   // overlaps old2 and old3
        let merged = ProviderManager.mergeShortGuide(full, with: short)
        XCTAssertEqual(merged.map(\.title), ["old1", "new2", "old4"])
    }

    func testMergeTreatsChangedStartAsOverlapAndTouchingAsNot() {
        let merged = ProviderManager.mergeShortGuide([e("a", 0, 100), e("b", 100, 200)], with: [e("a2", 10, 100)])
        XCTAssertEqual(merged.map(\.title), ["a2", "b"])
    }

    func testMergeSortsAndHandlesEmptySides() {
        XCTAssertEqual(ProviderManager.mergeShortGuide([], with: [e("s2", 50, 60), e("s1", 0, 50)]).map(\.title), ["s1", "s2"])
        XCTAssertEqual(ProviderManager.mergeShortGuide([e("f", 0, 1)], with: []).map(\.title), ["f"])
    }

    // MARK: - Storage

    private let a = UUID()
    private let b = UUID()

    private func xt(_ id: UUID, host: String = "http://h") -> Provider {
        Provider(id: id, name: "P", type: .xtreamCodes(host: URL(string: host)!, username: "u", password: "p"))
    }

    @MainActor
    private func manager() -> ProviderManager {
        let m = ProviderManager(automaticallyLoad: false)
        m.providers = [xt(a), xt(b)]
        return m
    }

    private func channel(_ provider: UUID, epg: String? = "ch") -> Channel {
        Channel(id: "1", name: "N", streamURL: URL(string: "http://h/1")!, epgChannelID: epg, providerID: provider)
    }

    @MainActor
    func testChannelWithNoGuideAtAllGetsShortGuide() {
        let m = manager()
        m.setShortEPG([e("now", 0, 100)], epgKey: "ch", for: m.providers[0])
        XCTAssertEqual(m.epgData.entries(for: channel(a))?.map(\.title), ["now"])
    }

    @MainActor
    func testShortGuideMergesIntoFullGuide() {
        let m = manager()
        m.setEPG(["ch": [e("old1", 0, 100), e("old2", 100, 200)]], for: m.providers[0])
        m.setShortEPG([e("new2", 100, 210)], epgKey: "ch", for: m.providers[0])
        XCTAssertEqual(m.epgData.entries(for: channel(a))?.map(\.title), ["old1", "new2"])
        XCTAssertEqual(m.epgData["ch"]?.map(\.title), ["old1", "new2"])   // owner updates the shared entry
    }

    @MainActor
    func testSharedEntryOwnedByAnotherAccountIsLeftAlone() {
        let m = manager()
        m.setEPG(["ch": [e("A show", 0, 100)]], for: m.providers[0])
        m.setShortEPG([e("B short", 0, 100)], epgKey: "ch", for: m.providers[1])
        XCTAssertEqual(m.epgData["ch"]?.map(\.title), ["A show"])
        XCTAssertEqual(m.epgData.entries(for: channel(b))?.map(\.title), ["B short"])
        XCTAssertEqual(m.epgData.entries(for: channel(a))?.map(\.title), ["A show"])
    }

    @MainActor
    func testFullRefreshSupersedesShortGuideForChannelsItCovers() {
        let m = manager()
        m.setShortEPG([e("short", 0, 100)], epgKey: "ch", for: m.providers[0])
        m.setShortEPG([e("lonely", 0, 100)], epgKey: "nofull", for: m.providers[0])
        m.setEPG(["ch": [e("fresh", 0, 100)]], for: m.providers[0])
        XCTAssertEqual(m.epgData.entries(for: channel(a))?.map(\.title), ["fresh"])
        // a channel the full guide does not cover keeps its short guide
        XCTAssertEqual(m.epgData.entries(for: channel(a, epg: "nofull"))?.map(\.title), ["lonely"])
    }

    @MainActor
    func testEmptyShortResultKeepsExistingData() {
        let m = manager()
        m.setShortEPG([e("kept", 0, 100)], epgKey: "ch", for: m.providers[0])
        m.setShortEPG([], epgKey: "ch", for: m.providers[0])
        XCTAssertEqual(m.epgData.entries(for: channel(a))?.map(\.title), ["kept"])
    }

    @MainActor
    func testLateResultForDisabledDeletedOrEditedAccountIsIgnored() {
        let m = manager()
        let started = m.providers[0]
        m.providers[0].isEnabled = false
        m.setShortEPG([e("late", 0, 100)], epgKey: "ch", for: started)
        XCTAssertTrue(m.epgData.isEmpty)

        m.providers[0] = xt(a)
        m.providers[0] = xt(a, host: "http://edited")
        m.setShortEPG([e("late", 0, 100)], epgKey: "ch", for: started)
        XCTAssertTrue(m.epgData.isEmpty)

        m.providers = [xt(b)]
        m.setShortEPG([e("late", 0, 100)], epgKey: "ch", for: started)
        XCTAssertTrue(m.epgData.isEmpty)
    }

    @MainActor
    func testRemoveAndPruneDropShortGuide() {
        let m = manager()
        m.setShortEPG([e("x", 0, 100)], epgKey: "ch", for: m.providers[0])
        m.setShortEPG([e("y", 0, 100)], epgKey: "ch", for: m.providers[1])
        m.providers[1].isEnabled = false
        m.pruneEPG()
        XCTAssertNil(m.epgData.entries(for: channel(b)).flatMap { $0.contains { $0.title == "y" } ? $0 : nil })
        m.removeEPG(for: a)
        XCTAssertTrue(m.epgData.isEmpty)
    }

    // MARK: - Key for channels without a guide id

    func testEmptyEPGChannelIDFallsBackToStreamID() {
        let c = channel(a, epg: "")
        XCTAssertEqual(c.epgKey, "1")
        XCTAssertEqual(c.scopedEPGKey, "\(a.uuidString):1")
    }

    // MARK: - Loader

    @MainActor
    private func loaderFixture(provider: Provider? = nil) -> (ShortEPGLoader, ProviderManager) {
        let m = ProviderManager(automaticallyLoad: false)
        m.providers = [provider ?? xt(a)]
        return (ShortEPGLoader(providerManager: m, session: MockURLProtocolHandler.makeSession()), m)
    }

    private var oneListing: Data { json([listing(title: b64("Live now"))]) }

    @MainActor
    func testLoaderFetchesOnceForOwningXtreamAccountAndStores() async {
        MockURLProtocolHandler.responseQueue = [.init(data: oneListing)]
        let (loader, m) = loaderFixture()
        await loader.load(channel(a))
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.count, 1)
        XCTAssertEqual(m.epgData.entries(for: channel(a))?.map(\.title), ["Live now"])
    }

    @MainActor
    func testLoaderMakesNoRequestForM3UCustomDisabledMissingOrUnknownAccounts() async {
        MockURLProtocolHandler.responseQueue = [.init(data: oneListing)]
        var (loader, m) = loaderFixture(provider: Provider(name: "M", type: .m3u(url: URL(string: "http://h/l.m3u")!, epgURL: nil)))
        await loader.load(channel(m.providers[0].id))

        var custom = channel(a); custom.isCustomPlaylist = true
        (loader, m) = loaderFixture()
        await loader.load(custom)
        await loader.load(channel(b))                         // not in the list
        var noProvider = channel(a); noProvider.providerID = nil
        await loader.load(noProvider)                          // old saved data
        var badID = channel(a)
        badID = Channel(id: "abc", name: "N", streamURL: badID.streamURL, providerID: a)
        await loader.load(badID)
        m.providers[0].isEnabled = false
        await loader.load(channel(a))
        XCTAssertTrue(MockURLProtocolHandler.capturedRequests.isEmpty)
    }

    @MainActor
    func testLoaderUsesOnlyOwningAccountsCredentials() async {
        MockURLProtocolHandler.responseQueue = [.init(data: oneListing)]
        let other = Provider(id: b, name: "P", type: .xtreamCodes(host: URL(string: "http://other")!, username: "ou", password: "op"))
        let m = ProviderManager(automaticallyLoad: false)
        m.providers = [xt(a), other]
        let loader = ShortEPGLoader(providerManager: m, session: MockURLProtocolHandler.makeSession())
        await loader.load(channel(b))
        let url = MockURLProtocolHandler.capturedRequests.first?.url?.absoluteString ?? ""
        XCTAssertTrue(url.hasPrefix("http://other/"))
        XCTAssertTrue(url.contains("username=ou"))
        XCTAssertFalse(url.contains("password=p&"))
    }

    @MainActor
    func testFailureLeavesExistingDataAndDoesNotThrow() async {
        let (loader, m) = loaderFixture()
        m.setShortEPG([EPGEntry(channelID: "ch", title: "kept", start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 100))], epgKey: "ch", for: m.providers[0])
        MockURLProtocolHandler.responseQueue = [.init(data: Data(), statusCode: 503)]
        await loader.load(channel(a))
        XCTAssertEqual(m.epgData.entries(for: channel(a))?.map(\.title), ["kept"])
    }

    @MainActor
    func testTuningElsewhereCancelsAndIgnoresLateResult() async {
        MockURLProtocolHandler.responseQueue = [.init(data: oneListing)]
        let (loader, m) = loaderFixture()
        loader.channelChanged(channel(a))
        loader.channelChanged(nil)                       // stopped / tuned away before it landed
        await loader.waitForPendingLoad()
        XCTAssertTrue(m.epgData.isEmpty)
    }

    @MainActor
    func testOnlyLastChannelOfFastSurfingIsApplied() async {
        MockURLProtocolHandler.responder = { req in
            let id = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "stream_id" }!.value!
            let t = Data(id.utf8).base64EncodedString()
            return .init(data: try! JSONSerialization.data(withJSONObject: ["epg_listings": [
                ["epg_id": "x", "title": t, "start_timestamp": 1_800_000_000, "stop_timestamp": 1_800_003_600],
            ]]))
        }
        let (loader, m) = loaderFixture()
        for i in 1...5 {
            loader.channelChanged(Channel(id: "\(i)", name: "N", streamURL: URL(string: "http://h/\(i)")!, providerID: a))
        }
        await loader.waitForPendingLoad()
        XCTAssertEqual(m.epgData.keys.filter { $0.hasPrefix(a.uuidString) }.sorted(), ["\(a.uuidString):5"])
    }
}
