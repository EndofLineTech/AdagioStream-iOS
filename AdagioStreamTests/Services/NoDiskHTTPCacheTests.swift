import XCTest
@testable import AdagioStream

/// Request URLs carry logins (Subsonic u/t/s, Xtream username/password, stream URLs), so no
/// session may write responses to the on-disk HTTP cache, Cache.db (beads_mobilemusic-j9ct).
final class NoDiskHTTPCacheTests: XCTestCase {

    /// URLSession.shared and every `.default` configuration fall back to URLCache.shared:
    /// Xtream, M3U, EPG, the stream probe. Relies on the hosting app's init having run
    /// `HTTPDiskCache.install()`.
    func testSharedURLCacheKeepsNothingOnDisk() {
        XCTAssertEqual(URLCache.shared.diskCapacity, 0)
    }

    func testNavidromeSessionHasNoCache() {
        XCTAssertNil(NavidromeAPI.makeDefaultSession().configuration.urlCache)
    }

    /// Cache.db from older builds is deleted once, files and all; the rest of the folder stays.
    func testPurgeOnceDeletesTheOldCacheFilesOnly() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir.appendingPathComponent("fsCachedData"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        for name in ["Cache.db", "Cache.db-wal", "Cache.db-shm", "fsCachedData/blob", "other.plist"] {
            try Data("u=a&t=b&s=c".utf8).write(to: dir.appendingPathComponent(name))
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "NoDiskHTTPCacheTests"))
        defaults.removePersistentDomain(forName: "NoDiskHTTPCacheTests")

        HTTPDiskCache.purgeOnce(defaults: defaults, directory: dir)

        for name in HTTPDiskCache.cacheFiles {
            XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent(name).path), name)
        }
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("other.plist").path))
        XCTAssertTrue(defaults.bool(forKey: "httpCache.purge.j9ct"))
    }

    func testPurgeRunsOnlyOnce() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "NoDiskHTTPCacheTests.once"))
        defaults.set(true, forKey: "httpCache.purge.j9ct")
        try Data().write(to: dir.appendingPathComponent("Cache.db"))

        HTTPDiskCache.purgeOnce(defaults: defaults, directory: dir)

        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("Cache.db").path))
        defaults.removePersistentDomain(forName: "NoDiskHTTPCacheTests.once")
    }
}
