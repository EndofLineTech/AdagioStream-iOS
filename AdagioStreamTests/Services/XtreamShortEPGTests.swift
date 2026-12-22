import Combine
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

    /// A listing `offset` seconds from the fixed decoding time. Typed `Int`s on
    /// purpose: arithmetic passed straight to `Any?` is too slow for CI's compiler.
    private func timed(_ title: String, at offset: Int, lasting length: Int) -> [String: Any] {
        let start: Int = 1_800_000_000 + offset
        let end: Int = start + length
        return listing(title: b64(title), start: start, end: end)
    }

    private func json(_ listings: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["epg_listings": listings])
    }

    /// Decoding tests use fixed times around 1_800_000_000; anything that goes
    /// through the real clock uses offsets from `t0` so it can't expire.
    /// Lazy: XCTest creates every test up front, minutes before the last one runs.
    private lazy var t0 = Date().timeIntervalSince1970.rounded()

    /// On now by the real clock.
    private func liveListing(_ title: String) -> [String: Any] {
        let start: TimeInterval = t0 - 60
        let end: TimeInterval = t0 + 3_600
        return listing(title: b64(title), start: start, end: end)
    }

    private func parse(_ data: Data, now: TimeInterval = 1_800_000_000) -> [EPGEntry] {
        XtreamCodesAPI.parseShortEPG(data, epgKey: "ch", now: Date(timeIntervalSince1970: now))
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
            timed("three days", at: 60, lasting: 259_200),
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
        var many: [[String: Any]] = []
        for i: Int in (0..<500).reversed() { many.append(timed("P\(i)", at: i * 60, lasting: 60)) }
        let entries = parse(json(many))
        XCTAssertEqual(entries.count, XtreamCodesAPI.maxShortEPGEntries)
        XCTAssertEqual(entries.map(\.start), entries.map(\.start).sorted())
    }

    func testEndedAndDuplicateProgrammesAreDroppedBeforeTheCap() {
        var listings: [[String: Any]] = []
        for i: Int in 0..<150 { listings.append(timed("old\(i)", at: -60 * (i + 1), lasting: 60)) }
        for _ in 0..<150 { listings.append(timed("now", at: 0, lasting: 3_600)) }
        // Newest first, so capping before sorting would lose the earliest ones.
        for i: Int in (1...150).reversed() { listings.append(timed("P\(i)", at: i * 3_600, lasting: 3_600)) }

        var expected: [String] = ["now"]
        for i: Int in 1..<XtreamCodesAPI.maxShortEPGEntries { expected.append("P\(i)") }
        let titles: [String] = parse(json(listings)).map(\.title)
        XCTAssertEqual(titles, expected)
    }

    func testProgrammeOver48HoursIsKeptOnlyWhileOnNow() {
        let day: Int = 86_400
        let listings: [[String: Any]] = [
            timed("on now", at: -day, lasting: 4 * day),
            timed("later", at: day, lasting: 4 * day),
        ]
        let entries = parse(json(listings))
        XCTAssertEqual(entries.map(\.title), ["on now"])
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
        MockURLProtocolHandler.responseQueue = [.init(data: json([liveListing("Now")]))]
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

    /// What URLSession really throws: the failing URL, credentials included, in `userInfo`.
    private func credentialedError() -> URLError {
        let url = URL(string: "http://example.com:8080/player_api.php?username=s3cretuser&password=s3cretpass")!
        return URLError(.notConnectedToInternet, userInfo: [
            NSURLErrorFailingURLErrorKey: url, NSURLErrorFailingURLStringErrorKey: url.absoluteString,
        ])
    }

    func testThrownErrorNeverCarriesTheRequestURL() async {
        XCTAssertTrue("\(credentialedError() as NSError)".contains("s3cretpass"), "fixture must carry the credentials")
        MockURLProtocolHandler.stubbedError = credentialedError()
        do { _ = try await api().getShortEPG(streamID: 1, epgKey: "ch"); XCTFail("expected throw") } catch {
            var dumped = ""
            dump(error, to: &dumped)
            let nsError = error as NSError
            let forms: [String] = ["\(error)", error.localizedDescription, "\(nsError)", "\(nsError.userInfo)", dumped]
            let all: String = forms.joined(separator: " ")
            for secret in ["s3cret", "example.com", "p&ss", "p%26ss", "us%20er"] { XCTAssertFalse(all.contains(secret), secret) }
        }
    }

    @MainActor
    func testFailureLogHoldsNoCredentialsOrServer() async throws {
        let log = DebugLogger.shared
        let wasEnabled = log.isEnabled
        log.isEnabled = true
        defer { log.isEnabled = wasEnabled }
        func logged() throws -> String {
            _ = log.isEnabled   // the writer is a serial queue; this waits for it
            return try String(contentsOf: log.logFileURL, encoding: .utf8)
        }
        log.log("short guide test marker", category: .providers)
        let before = try logged().components(separatedBy: "short guide unavailable").count

        MockURLProtocolHandler.stubbedError = credentialedError()
        let (loader, m) = loaderFixture()
        await loader.load(channel(a))

        let text = try logged()
        XCTAssertEqual(text.components(separatedBy: "short guide unavailable").count, before + 1)
        let line = text.components(separatedBy: "\n").last { $0.contains("short guide unavailable") } ?? ""
        for secret in ["s3cret", "example.com", "http", "username", "password"] { XCTAssertFalse(line.contains(secret), secret) }
        XCTAssertNil(m.error)
        XCTAssertTrue(m.epgData.isEmpty)
    }

    // MARK: - Merge by overlap (Q1 default)

    private func e(_ title: String, _ start: TimeInterval, _ end: TimeInterval) -> EPGEntry {
        EPGEntry(channelID: "ch", title: title, start: Date(timeIntervalSince1970: t0 + start), end: Date(timeIntervalSince1970: t0 + end))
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

    // MARK: - Shared entries: full guides decide the owner

    private let c = UUID()

    /// A and B are Xtream accounts in either order; C is an M3U account with no guide.
    @MainActor
    private func threeAccounts(_ first: UUID, _ second: UUID) -> (ProviderManager, (UUID) -> [String]?) {
        let m = ProviderManager(automaticallyLoad: false)
        m.providers = [xt(first), xt(second), Provider(id: c, name: "M", type: .m3u(url: URL(string: "http://h/l.m3u")!, epgURL: nil))]
        return (m, { id in m.epgData.entries(for: self.channel(id))?.map(\.title) })
    }

    @MainActor
    func testShortGuideNeverReplacesAnotherAccountsFullDayInEitherOrder() {
        for order in [[a, b], [b, a]] {
            let (m, titles) = threeAccounts(order[0], order[1])
            let accountA = m.providers.first { $0.id == a }!, accountB = m.providers.first { $0.id == b }!
            m.setEPG(["ch": [e("B1", -50, 100), e("B2", 100, 200), e("B3", 200, 300)]], for: accountB)
            m.setShortEPG([e("A1", -50, 100)], epgKey: "ch", for: accountA)
            XCTAssertEqual(titles(a), ["A1", "B2", "B3"])
            XCTAssertEqual(titles(b), ["B1", "B2", "B3"])
            XCTAssertEqual(titles(c), ["B1", "B2", "B3"])
            // the owner's own short guide does update the shared entry
            m.setShortEPG([e("B2 short", 100, 200)], epgKey: "ch", for: accountB)
            XCTAssertEqual(titles(c), ["B1", "B2 short", "B3"])
            XCTAssertEqual(titles(a), ["A1", "B2 short", "B3"])
        }
    }

    @MainActor
    func testShortGuideCreatesSharedEntryOnlyUntilAFullGuideArrives() {
        for order in [[a, b], [b, a]] {
            let (m, titles) = threeAccounts(order[0], order[1])
            let accountA = m.providers.first { $0.id == a }!, accountB = m.providers.first { $0.id == b }!
            m.setShortEPG([e("A1", -50, 100)], epgKey: "ch", for: accountA)
            XCTAssertEqual(titles(c), ["A1"])
            XCTAssertEqual(titles(b), ["A1"])
            m.setEPG(["ch": [e("B1", -50, 100), e("B2", 100, 200)]], for: accountB)
            XCTAssertEqual(titles(c), ["B1", "B2"])
            XCTAssertEqual(titles(a), ["A1", "B2"])
        }
    }

    @MainActor
    func testEndedShortProgrammesStopHidingOtherListings() {
        for order in [[a, b], [b, a]] {
            let (m, titles) = threeAccounts(order[0], order[1])
            var now = Date(timeIntervalSince1970: t0)
            m.epgNow = { now }
            m.setEPG(["ch": [e("B1", -50, 100), e("B2", 100, 400)]], for: m.providers.first { $0.id == b }!)
            // A2 overlaps the start of B2, then ends while B2 is still on.
            m.setShortEPG([e("A1", -50, 100), e("A2", 100, 150)], epgKey: "ch", for: m.providers.first { $0.id == a }!)
            XCTAssertEqual(titles(a), ["A1", "A2"])
            now += 100
            m.rebuildEPG()
            XCTAssertEqual(titles(a), ["B1", "A2"])
            now += 50
            m.rebuildEPG()
            XCTAssertEqual(titles(a), ["B1", "B2"])
            XCTAssertNil(m.epgData["\(a.uuidString):ch"])
            XCTAssertEqual(titles(c), ["B1", "B2"])
        }
    }

    @MainActor
    func testChannelFallsBackByItselfWhenShortProgrammesEnd() async throws {
        let (m, titles) = threeAccounts(a, b)
        m.setEPG(["ch": [e("B1", -50, 1_000)]], for: m.providers[1])
        let soon = EPGEntry(channelID: "ch", title: "A1", start: Date() - 10, end: Date() + 1.5)
        m.setShortEPG([soon], epgKey: "ch", for: m.providers[0])
        m.setShortEPG([soon], epgKey: "only short", for: m.providers[0])
        XCTAssertEqual(titles(a), ["A1"])
        let deadline = Date() + 15
        while titles(a) == ["A1"], Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(titles(a), ["B1"])
        XCTAssertNil(m.epgData["only short"])
    }

    // MARK: - Channels without a guide id

    @MainActor
    func testMissingGuideIDUsesAPrivateStreamKey() {
        for epg in [nil, ""] as [String?] {
            let ch = channel(a, epg: epg)
            XCTAssertEqual(ch.epgKey, "stream:1")
            let (m, _) = threeAccounts(a, b)
            // An unrelated guide whose id is the same number as the stream id.
            m.setEPG(["1": [e("unrelated", 0, 100)]], for: m.providers[0])
            XCTAssertNil(m.epgData.entries(for: ch))
            XCTAssertNil(m.epgData.entries(for: channel(b, epg: epg)))

            m.setShortEPG([e("mine", 0, 100)], epgKey: ch.epgKey, for: m.providers[0])
            XCTAssertEqual(m.epgData.entries(for: ch)?.map(\.title), ["mine"])
            XCTAssertNil(m.epgData[ch.epgKey], "never shared")
            XCTAssertNil(m.epgData.entries(for: channel(b, epg: epg)))
            XCTAssertNil(m.epgData.entries(for: channel(c, epg: epg)))
        }
    }

    // MARK: - Loader

    @MainActor
    private func loaderFixture(provider: Provider? = nil) -> (ShortEPGLoader, ProviderManager) {
        let m = ProviderManager(automaticallyLoad: false)
        m.providers = [provider ?? xt(a)]
        return (ShortEPGLoader(providerManager: m, session: MockURLProtocolHandler.makeSession()), m)
    }

    private var oneListing: Data { json([liveListing("Live now")]) }

    @MainActor
    func testLoaderFetchesOnceForOwningXtreamAccountAndStores() async {
        MockURLProtocolHandler.responseQueue = [.init(data: oneListing)]
        let (loader, m) = loaderFixture()
        await loader.load(channel(a))
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.count, 1)
        XCTAssertEqual(m.epgData.entries(for: channel(a))?.map(\.title), ["Live now"])
    }

    /// beads_mobilemusic-wejo: the channel ID of a second account starts with the account.
    @MainActor
    func testLoaderAsksForTheSentStreamNumber() async {
        MockURLProtocolHandler.responseQueue = [.init(data: oneListing)]
        let (loader, m) = loaderFixture()
        let scoped = Channel(
            id: Channel.scopedID("1", in: a), name: "N", streamURL: URL(string: "http://h/1")!, providerID: a
        )
        await loader.load(scoped)
        let query = MockURLProtocolHandler.capturedRequests.first?.url?.query?.components(separatedBy: "&")
        XCTAssertEqual(query?.contains("stream_id=1"), true)
        XCTAssertEqual(m.epgData.entries(for: scoped)?.map(\.title), ["Live now"])
        XCTAssertNotNil(m.epgData["\(a.uuidString):stream:1"])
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
        m.setShortEPG([e("kept", 0, 100)], epgKey: "ch", for: m.providers[0])
        MockURLProtocolHandler.responseQueue = [.init(data: Data(), statusCode: 503)]
        await loader.load(channel(a))
        XCTAssertEqual(m.epgData.entries(for: channel(a))?.map(\.title), ["kept"])
    }

    /// Answers every request with one programme titled with its stream id, and
    /// holds the answer for `held` until `gate` is signalled.
    private func respondWithStreamIDs(holding held: String? = nil, started: XCTestExpectation? = nil, gate: DispatchSemaphore? = nil) {
        let start: TimeInterval = t0 - 60
        let end: TimeInterval = t0 + 3_600
        MockURLProtocolHandler.responder = { req in
            let id = Self.streamID(req)
            if id == held { started?.fulfill(); _ = gate?.wait(timeout: .now() + 10) }
            let title: String = Data("S\(id)".utf8).base64EncodedString()
            let item: [String: Any] = ["epg_id": "x", "title": title, "start_timestamp": start, "stop_timestamp": end]
            let body: [String: Any] = ["epg_listings": [item]]
            return MockURLProtocolHandler.Response(data: try! JSONSerialization.data(withJSONObject: body))
        }
    }

    private static func streamID(_ req: URLRequest) -> String {
        URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "stream_id" }!.value!
    }

    private func stream(_ id: String, _ provider: UUID? = nil) -> Channel {
        Channel(id: id, name: "N", streamURL: URL(string: "http://h/\(id)")!, providerID: provider ?? a)
    }

    @MainActor
    func testResponseArrivingAfterTuningElsewhereIsNotApplied() async {
        let started = expectation(description: "first request is in flight")
        let gate = DispatchSemaphore(value: 0)
        respondWithStreamIDs(holding: "1", started: started, gate: gate)
        let (loader, m) = loaderFixture()
        loader.channelChanged(stream("1"))
        let first = loader.task
        await fulfillment(of: [started], timeout: 5)
        loader.channelChanged(stream("2"))
        gate.signal()
        await first?.value
        await loader.task?.value
        XCTAssertNil(m.epgData.entries(for: stream("1")))
        XCTAssertEqual(m.epgData.entries(for: stream("2"))?.map(\.title), ["S2"])
    }

    @MainActor
    func testOpeningAChannelsGuideDoesNotCancelThePlayingChannelsRequest() async {
        let started = expectation(description: "playing channel's request is in flight")
        let gate = DispatchSemaphore(value: 0)
        respondWithStreamIDs(holding: "1", started: started, gate: gate)
        let (loader, m) = loaderFixture()
        loader.channelChanged(stream("1"))
        await fulfillment(of: [started], timeout: 5)
        async let guide: Void = loader.load(stream("2"))   // what EPGView does
        gate.signal()
        await guide
        await loader.task?.value
        XCTAssertEqual(m.epgData.entries(for: stream("1"))?.map(\.title), ["S1"])
        XCTAssertEqual(m.epgData.entries(for: stream("2"))?.map(\.title), ["S2"])
    }

    @MainActor
    func testStartMakesOneRequestPerChannelChange() async {
        respondWithStreamIDs()
        let m = manager()
        let loader = ShortEPGLoader(providerManager: m, session: MockURLProtocolHandler.makeSession())
        let current = PassthroughSubject<Channel?, Never>()
        loader.start(observing: current.eraseToAnyPublisher())
        loader.start(observing: current.eraseToAnyPublisher())   // a second start must not double up
        func tune(_ channel: Channel?) async { current.send(channel); await loader.task?.value }

        await tune(nil)
        await tune(stream("1"))
        var favourited = stream("1"); favourited.isFavorite = true
        await tune(stream("1"))
        await tune(favourited)
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.map(Self.streamID), ["1"], "retuning the same channel")
        await tune(stream("2"))
        await tune(stream("2", b))   // same stream id, other account
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.map(Self.streamID), ["1", "2", "2"])
        await tune(nil)
        await tune(stream("2", b))   // stopped, then played again
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.count, 4)
    }

    @MainActor
    func testDefaultSessionKeepsNothingOnDisk() {
        let loader = ShortEPGLoader(providerManager: manager())
        XCTAssertNil(loader.session.configuration.urlCache)
        XCTAssertFalse(loader.session === URLSession.shared)
    }

    @MainActor
    func testOnlyLastChannelOfFastSurfingIsApplied() async {
        respondWithStreamIDs()
        let (loader, m) = loaderFixture()
        for i in 1...5 { loader.channelChanged(stream("\(i)")) }
        await loader.task?.value
        XCTAssertEqual(Array(m.epgData.keys), ["\(a.uuidString):stream:5"])
    }
}
