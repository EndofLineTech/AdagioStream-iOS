// 0xy.2 — Tests for ImageCacheService.coverArtCacheKey stable key derivation.
//
// The critical property: the same (host, coverArtID, size) triple must always
// produce the same key regardless of when it's called, what auth salt was used
// to build the fetch URL, or any other per-request state.

import XCTest
@testable import AdagioStream

final class ImageCacheServiceTests: XCTestCase {

    // MARK: - Stable key — same inputs produce same key

    func testSameInputsProduceSameKey() {
        let key1 = ImageCacheService.coverArtCacheKey(
            host: "https://music.example.com",
            coverArtID: "al-42",
            size: 300
        )
        let key2 = ImageCacheService.coverArtCacheKey(
            host: "https://music.example.com",
            coverArtID: "al-42",
            size: 300
        )
        XCTAssertEqual(key1, key2,
            "Same (host, coverArtID, size) must always produce the same cache key")
    }

    // MARK: - Stable key — different inputs produce different keys

    func testDifferentCoverArtIDsProduceDifferentKeys() {
        let keyA = ImageCacheService.coverArtCacheKey(
            host: "https://music.example.com",
            coverArtID: "al-1",
            size: 300
        )
        let keyB = ImageCacheService.coverArtCacheKey(
            host: "https://music.example.com",
            coverArtID: "al-2",
            size: 300
        )
        XCTAssertNotEqual(keyA, keyB,
            "Different coverArtIDs must produce different keys")
    }

    func testDifferentSizesProduceDifferentKeys() {
        let key64 = ImageCacheService.coverArtCacheKey(
            host: "https://music.example.com",
            coverArtID: "al-42",
            size: 64
        )
        let key300 = ImageCacheService.coverArtCacheKey(
            host: "https://music.example.com",
            coverArtID: "al-42",
            size: 300
        )
        XCTAssertNotEqual(key64, key300,
            "Different requested sizes must produce different keys")
    }

    func testNilSizeDistinctFromExplicitSize() {
        let keyFull = ImageCacheService.coverArtCacheKey(
            host: "https://music.example.com",
            coverArtID: "al-42",
            size: nil
        )
        let key300 = ImageCacheService.coverArtCacheKey(
            host: "https://music.example.com",
            coverArtID: "al-42",
            size: 300
        )
        XCTAssertNotEqual(keyFull, key300,
            "nil size (full image) must produce a different key than an explicit size")
    }

    func testDifferentHostsProduceDifferentKeys() {
        let keyA = ImageCacheService.coverArtCacheKey(
            host: "https://music.example.com",
            coverArtID: "al-42",
            size: 300
        )
        let keyB = ImageCacheService.coverArtCacheKey(
            host: "https://other.server.com",
            coverArtID: "al-42",
            size: 300
        )
        XCTAssertNotEqual(keyA, keyB,
            "Different server hosts must produce different keys")
    }

    // MARK: - Key format

    func testKeyIsNonEmpty() {
        let key = ImageCacheService.coverArtCacheKey(
            host: "https://music.example.com",
            coverArtID: "tr-99",
            size: 128
        )
        XCTAssertFalse(key.isEmpty, "Cache key must not be empty")
    }

    func testKeyIs64HexCharacters() {
        // SHA-256 produces 32 bytes → 64 lowercase hex chars.
        let key = ImageCacheService.coverArtCacheKey(
            host: "https://music.example.com",
            coverArtID: "tr-99",
            size: 128
        )
        XCTAssertEqual(key.count, 64,
            "SHA-256 key must be exactly 64 hex characters")
        XCTAssertTrue(key.allSatisfy { $0.isHexDigit },
            "Key must contain only hexadecimal characters")
    }

    // MARK: - Auth-salt independence

    /// Core correctness property: a different auth salt in the fetch URL must
    /// NOT affect the cache key, because the key is derived from
    /// (host, coverArtID, size) — not from the authed URL.
    func testCacheKeyIsIndependentOfAuthSalt() {
        let host = "https://music.example.com"
        let coverArtID = "al-7"

        // Simulate two calls to coverArtURL with different random salts.
        let api1 = NavidromeAPI(host: URL(string: host)!, username: "alice", password: "pw1")
        let api2 = NavidromeAPI(host: URL(string: host)!, username: "alice", password: "pw1")

        // Two different authed URLs (salts differ per call).
        let url1 = api1.coverArtURL(id: coverArtID, size: 300)
        let url2 = api2.coverArtURL(id: coverArtID, size: 300)

        // The authed URLs will almost certainly differ due to random salts.
        // (In the vanishingly-unlikely event salts collide the URLs match,
        // which also satisfies our invariant — but the interesting case is when
        // they differ, so we only assert the key property, not URL inequality.)
        let key1 = ImageCacheService.coverArtCacheKey(host: host, coverArtID: coverArtID, size: 300)
        let key2 = ImageCacheService.coverArtCacheKey(host: host, coverArtID: coverArtID, size: 300)

        XCTAssertEqual(key1, key2,
            "Cache key must be identical regardless of which authed URL was used to fetch")

        // Confirm neither URL is nil (i.e. URL construction itself still works).
        XCTAssertNotNil(url1, "coverArtURL must return a non-nil URL")
        XCTAssertNotNil(url2, "coverArtURL must return a non-nil URL")
    }

    // MARK: - Staleness revalidation (beads_mobilemusic-7dy)
    //
    // Dispatcharr serves logos at stable URLs, so disk hits are only trusted
    // within a 24h TTL. isFresh is the extracted pure decision.

    func testFreshJustUnderTTL() {
        let now = Date()
        let modified = now.addingTimeInterval(-(ImageCacheService.freshnessTTL - 1))
        XCTAssertTrue(ImageCacheService.isFresh(modifiedAt: modified, now: now),
            "A file modified 1s inside the TTL must be fresh")
    }

    func testStaleExactlyAtTTL() {
        let now = Date()
        let modified = now.addingTimeInterval(-ImageCacheService.freshnessTTL)
        XCTAssertFalse(ImageCacheService.isFresh(modifiedAt: modified, now: now),
            "A file modified exactly TTL ago must be stale (boundary is exclusive)")
    }

    func testStaleBeyondTTL() {
        let now = Date()
        let modified = now.addingTimeInterval(-(ImageCacheService.freshnessTTL + 3600))
        XCTAssertFalse(ImageCacheService.isFresh(modifiedAt: modified, now: now),
            "A file older than the TTL must be stale")
    }

    func testMissingModificationDateIsStale() {
        XCTAssertFalse(ImageCacheService.isFresh(modifiedAt: nil),
            "Missing mtime must count as stale, forcing a revalidation fetch")
    }

    func testDefaultTTLIs24Hours() {
        XCTAssertEqual(ImageCacheService.freshnessTTL, 24 * 60 * 60)
    }

    // MARK: - clearAll

    func testClearAllLeavesUsableEmptyCacheDir() async {
        // StorageLocation gives a test run its own directory, so this is
        // safe to run against the real actor.
        await ImageCacheService.shared.clearAll()

        let appSupport = StorageLocation.applicationSupport
        let cacheDir = appSupport.appendingPathComponent("AdagioStream/image-cache", isDirectory: true)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheDir.path, isDirectory: &isDir),
            "clearAll must recreate the cache directory")
        XCTAssertTrue(isDir.boolValue)
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? []
        XCTAssertTrue(contents.isEmpty, "clearAll must leave the cache directory empty")
    }
}

// 2vs3 — no Audiobookshelf sign-in token reaches disk through an image fetch.
final class ImageCacheTokenTests: XCTestCase {

    override func setUp() { super.setUp(); MockURLProtocolHandler.reset() }
    override func tearDown() { MockURLProtocolHandler.reset(); super.tearDown() }

    private func makeAPI(host: String = "https://h", providerID: String = "PID", token: String = "TOK") -> AudiobookshelfAPI {
        let auth = AudiobookshelfAuth(
            host: URL(string: host)!, username: "u", password: "p", providerID: providerID,
            session: MockURLProtocolHandler.makeSession(),
            loadTokens: { _ in .init(accessToken: token, refreshToken: "R") },
            saveTokens: { _, _ in }, clearTokens: { _ in }
        )
        return AudiobookshelfAPI(host: URL(string: host)!, auth: auth)
    }

    func testCoverFetchSendsTokenInHeaderOnly() async throws {
        let url = await makeAPI().coverURL(itemID: "abc")!
        MockURLProtocolHandler.responseQueue = [.init(data: Data([1, 2, 3]))]
        let data = try await ImageCacheService.fetchData(url)
        XCTAssertEqual(data, Data([1, 2, 3]))
        let sent = try XCTUnwrap(MockURLProtocolHandler.capturedRequests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer TOK")
        XCTAssertFalse(sent.url!.absoluteString.contains("TOK"))
        XCTAssertNil(sent.url!.fragment, "the account marker stays on the device")
        XCTAssertEqual(sent.url!.path, "/api/items/abc/cover")
    }

    func testCoverFetchFailsOnServerError() async {
        let url = await makeAPI().coverURL(itemID: "abc")!
        MockURLProtocolHandler.responseQueue = [.init(data: Data(), statusCode: 404)]
        do { _ = try await ImageCacheService.fetchData(url); XCTFail("a 404 is no image") } catch {}
    }

    func testAccountMarkerOnAnotherHostGetsNoToken() async {
        _ = await makeAPI().coverURL(itemID: "abc")  // registers PID for https://h
        let foreign = URL(string: "https://evil.example/api/items/abc/cover#abs-account=PID")!
        XCTAssertNil(ABSCoverAccounts.auth(for: foreign), "a token goes only to its own server")
    }

    func testNoSessionThatFetchesImagesKeepsAURLCache() {
        XCTAssertNil(ImageCacheService.session.configuration.urlCache)
        XCTAssertNil(AudiobookshelfAuth.makeDefaultSession().configuration.urlCache)
    }

    func testCoverCacheKeyIsStableAcrossTokensAndScopedByAccount() async {
        let a = await makeAPI(token: "OLD").coverURL(itemID: "abc")!
        let b = await makeAPI(token: "NEW").coverURL(itemID: "abc")!
        let other = await makeAPI(providerID: "PID2", token: "NEW").coverURL(itemID: "abc")!
        XCTAssertEqual(ImageCacheService.cacheKey(for: a), ImageCacheService.cacheKey(for: b))
        XCTAssertNotEqual(ImageCacheService.cacheKey(for: a), ImageCacheService.cacheKey(for: other))
    }

    func testCacheKeyIgnoresQueryOrder() {
        let a = URL(string: "https://h/c?width=400&format=webp")!
        let b = URL(string: "https://h/c?format=webp&width=400")!
        XCTAssertEqual(ImageCacheService.cacheKey(for: a), ImageCacheService.cacheKey(for: b))
    }

    func testLegacyCachesArePurgedOnce() throws {
        let defaults = UserDefaults(suiteName: "2vs3-\(UUID())")!
        let cache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = dir.appendingPathComponent("old.dat")
        try Data([1]).write(to: old)
        let request = URLRequest(url: URL(string: "https://h/api/items/abc/cover?token=TOK")!)
        let response = CachedURLResponse(response: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data: Data([1]))
        cache.storeCachedResponse(response, for: request)

        ImageCacheService.purgeTokenCachesOnce(defaults: defaults, urlCache: cache, cacheDir: dir)
        XCTAssertNil(cache.cachedResponse(for: request))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))

        cache.storeCachedResponse(response, for: request)
        ImageCacheService.purgeTokenCachesOnce(defaults: defaults, urlCache: cache, cacheDir: dir)
        XCTAssertNotNil(cache.cachedResponse(for: request), "the purge runs once")
    }
}
