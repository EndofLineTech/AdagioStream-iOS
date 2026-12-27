import XCTest
import UIKit
@testable import AdagioStream

// beads_mobilemusic-gjuk — download covers: older downloads get theirs once per launch, a
// missing cover is fetched again (Android AudiobookDownloader.kt:99-110), the storage total
// counts it (AudiobookDownloadManager.kt:337-340), and the token-bearing cover URL never
// reaches a cache.
@MainActor
final class DownloadCoverTests: XCTestCase {

    private var store: NavidromeStore!
    private var manager: DownloadManager!
    private var fetched: [URL] = []
    private let owner = "account-a"
    private let bookID = "li_cover_test"

    override func setUp() async throws {
        store = try makeInMemoryNavidromeStore()
        manager = DownloadManager(store: store)
        fetched = []
    }

    override func tearDown() async throws {
        if let dir = DownloadManager.bookDirectoryURL(bookID: bookID, accountID: owner) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private var png: Data {
        UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { ctx in
            UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
    }

    private func api() throws -> AudiobookshelfAPI {
        let host = try XCTUnwrap(URL(string: "https://abs.example.test"))
        let auth = AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: owner,
                                      loadTokens: { _ in .init(accessToken: "SECRET", refreshToken: "R") },
                                      saveTokens: { _, _ in }, clearTokens: { _ in })
        return AudiobookshelfAPI(host: host, auth: auth)
    }

    /// A finished one-file download made before covers were saved (no cover file).
    private func saveOldDownload() throws -> AudiobookDownloadRecord {
        let path = try XCTUnwrap(DownloadManager.bookFilePath(bookID: bookID, accountID: owner, ino: "ino"))
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: URL(fileURLWithPath: path))
        let record = AudiobookDownloadRecord(
            id: bookID, title: "Book", status: .completed,
            files: [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 10,
                                          localPath: DownloadManager.storedPath(for: URL(fileURLWithPath: path)))],
            chapters: [], createdAt: 0, updatedAt: 0, accountID: owner
        )
        try store.upsert(audiobookDownload: record)
        manager.refreshAudiobookDownloads()
        return record
    }

    private var coverPath: String { DownloadManager.coverFileURL(recordID: bookID, accountID: owner)!.path }

    func testBackfillSavesTheMissingCoverOnceAndOnlyOnce() async throws {
        _ = try saveOldDownload()
        let api = try api()
        let image = png
        manager.fetchCover = { [unowned self] url in fetched.append(url); return image }

        await manager.backfillCovers { $0 == self.owner ? api : nil }
        XCTAssertEqual(fetched.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: coverPath))

        try FileManager.default.removeItem(atPath: coverPath)
        await manager.backfillCovers { _ in api }
        XCTAssertEqual(fetched.count, 1, "once per launch: no repeat fetch")
    }

    func testFailedBackfillChangesNothingAndIsNotRetriedThisLaunch() async throws {
        let before = try saveOldDownload()
        let api = try api()
        manager.fetchCover = { [unowned self] url in fetched.append(url); throw URLError(.notConnectedToInternet) }

        await manager.backfillCovers { _ in api }
        await manager.backfillCovers { _ in api }

        XCTAssertEqual(fetched.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: coverPath))
        XCTAssertEqual(try store.audiobookDownload(forBook: bookID, accountID: owner), before)
        XCTAssertTrue(try XCTUnwrap(store.audiobookDownload(forBook: bookID, accountID: owner)).allFilesPresent)
    }

    func testBackfillWaitsForTheAccount() async throws {
        _ = try saveOldDownload()
        let api = try api()
        manager.fetchCover = { [unowned self] url in fetched.append(url); return png }

        await manager.backfillCovers { _ in nil }     // accounts not read yet
        XCTAssertEqual(fetched.count, 0)
        await manager.backfillCovers { _ in api }
        XCTAssertEqual(fetched.count, 1)
    }

    func testBackfillSkipsADownloadThatHasItsCover() async throws {
        _ = try saveOldDownload()
        try png.write(to: URL(fileURLWithPath: coverPath))
        manager.fetchCover = { [unowned self] url in fetched.append(url); return png }
        await manager.backfillCovers { _ in try? self.api() }
        XCTAssertEqual(fetched.count, 0)
    }

    func testNotAnImageIsNotSaved() async throws {
        _ = try saveOldDownload()
        manager.fetchCover = { _ in Data("<html>login</html>".utf8) }
        await manager.backfillCovers { _ in try? self.api() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: coverPath))
    }

    func testStorageTotalCountsBookFilesAndCover() throws {
        _ = try saveOldDownload()
        let audio = manager.totalDownloadedBytes()
        XCTAssertEqual(audio, 5)
        try png.write(to: URL(fileURLWithPath: coverPath))
        XCTAssertEqual(manager.totalDownloadedBytes(), 5 + Int64(png.count))
    }

    func testCoverSessionKeepsNothing() {
        let config = DownloadManager.coverSession.configuration
        XCTAssertNil(config.urlCache, "the cover URL carries the sign-in token")
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }
}
