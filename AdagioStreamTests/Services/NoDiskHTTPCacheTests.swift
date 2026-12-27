import XCTest
@testable import AdagioStream

/// Request URLs carry logins (Subsonic u/t/s, Xtream username/password, stream URLs), so no
/// session may write responses to the on-disk HTTP cache, Cache.db (beads_mobilemusic-j9ct).
final class NoDiskHTTPCacheTests: XCTestCase {

    /// URLSession.shared and every `.default` configuration fall back to URLCache.shared:
    /// Xtream, M3U, EPG, the stream probe. The app installs a memory-only one at launch.
    func testSharedURLCacheKeepsNothingOnDisk() {
        XCTAssertEqual(URLCache.shared.diskCapacity, 0)
    }

    func testNavidromeSessionHasNoCache() {
        XCTAssertNil(NavidromeAPI.makeDefaultSession().configuration.urlCache)
    }



    /// Cache.db from older builds is emptied once, though URLCache.shared no longer reaches it.
    func testPurgeOnceEmptiesTheOldDiskCache() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "NoDiskHTTPCacheTests"))
        defaults.removePersistentDomain(forName: "NoDiskHTTPCacheTests")
        let url = URL(string: "https://example.com/rest/ping?u=a&t=b&s=c")!
        let request = URLRequest(url: url)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Cache-Control": "max-age=3600"])!
        let old = URLCache(memoryCapacity: 0, diskCapacity: 10_000_000, directory: nil)
        old.storeCachedResponse(CachedURLResponse(response: response, data: Data("x".utf8)), for: request)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertNotNil(old.cachedResponse(for: request), "on disk, as before j9ct")

        HTTPDiskCache.purgeOnce(defaults: defaults)
        Thread.sleep(forTimeInterval: 1)

        let reopened = URLCache(memoryCapacity: 0, diskCapacity: 10_000_000, directory: nil)
        XCTAssertNil(reopened.cachedResponse(for: request))
        XCTAssertTrue(defaults.bool(forKey: "httpCache.purge.j9ct"))
    }
}
