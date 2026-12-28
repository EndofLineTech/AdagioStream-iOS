import XCTest
import UIKit
@testable import AdagioStream

// beads_mobilemusic-gjuk — download covers: older downloads get theirs once per launch, a
// missing cover is fetched again (Android AudiobookDownloader.kt:99-110), the storage total
// counts it (AudiobookDownloadManager.kt:337-340), and the token never goes in a URL or cache.
@MainActor
final class DownloadCoverTests: XCTestCase {

    private var store: NavidromeStore!
    private var manager: DownloadManager!
    private var tokens: AudiobookshelfAuth.Tokens?
    private let owner = "account-a"
    private let bookID = "li_cover_test"

    override func setUp() async throws {
        store = try makeInMemoryNavidromeStore()
        manager = DownloadManager(store: store)
        tokens = .init(accessToken: "SECRET", refreshToken: "R")
        MockURLProtocolHandler.reset()
    }

    override func tearDown() async throws {
        MockURLProtocolHandler.reset()
        for owner in [owner, nil] as [String?] {
            if let dir = DownloadManager.bookDirectoryURL(bookID: bookID, accountID: owner) {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    private static let png: Data = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { ctx in
        UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
    }

    private var coverRequests: [URLRequest] {
        MockURLProtocolHandler.capturedRequests.filter { $0.url?.path.hasSuffix("/cover") == true }
    }

    /// Answers every cover request with `cover`, anything else with `{}`.
    private func serve(_ cover: MockURLProtocolHandler.Response = .init(data: png)) {
        MockURLProtocolHandler.responder = { req in
            req.url?.path.hasSuffix("/cover") == true ? cover : .init(json: "{}")
        }
    }

    private func api() throws -> AudiobookshelfAPI {
        let host = try XCTUnwrap(URL(string: "https://abs.example.test"))
        let auth = AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: owner,
                                      session: MockURLProtocolHandler.makeSession(),
                                      loadTokens: { _ in self.tokens },
                                      saveTokens: { t, _ in self.tokens = t }, clearTokens: { _ in self.tokens = nil })
        return AudiobookshelfAPI(host: host, auth: auth)
    }

    /// A one-file download made before covers were saved (no cover file). `legacyFolder`: its files
    /// in `abs/<id>/`, as a copy saved before r1kr and given an owner later (du1o).
    @discardableResult
    private func saveOldDownload(status: DownloadStatus = .completed, legacyFolder: Bool = false) throws -> AudiobookDownloadRecord {
        let path = try XCTUnwrap(DownloadManager.bookFilePath(bookID: bookID, accountID: legacyFolder ? nil : owner, ino: "ino"))
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: URL(fileURLWithPath: path))
        let record = AudiobookDownloadRecord(
            id: bookID, title: "Book", status: status,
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
        try saveOldDownload()
        serve()
        let api = try api()

        await manager.backfillCovers { $0 == self.owner ? api : nil }
        XCTAssertEqual(coverRequests.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: coverPath))

        try FileManager.default.removeItem(atPath: coverPath)
        await manager.backfillCovers { _ in api }
        XCTAssertEqual(coverRequests.count, 1, "once per launch: no repeat fetch")
    }

    func testTokenGoesInTheHeaderNeverTheURL() async throws {
        try saveOldDownload()
        serve()
        await manager.backfillCovers { _ in try? self.api() }
        let request = try XCTUnwrap(coverRequests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer SECRET")
        XCTAssertFalse(request.url!.absoluteString.contains("SECRET"))
        XCTAssertFalse(request.url!.absoluteString.contains("token"))
    }

    func testExpiredTokenIsRefreshedAndTheCoverSaved() async throws {
        try saveOldDownload()
        MockURLProtocolHandler.responder = { req in
            if req.url?.path == "/auth/refresh" {
                return .init(json: #"{"user":{"accessToken":"FRESH"},"refreshToken":"R2"}"#)
            }
            let fresh = req.value(forHTTPHeaderField: "Authorization") == "Bearer FRESH"
            return fresh ? .init(data: Self.png) : .init(data: Data("Unauthorized".utf8), statusCode: 401)
        }
        await manager.backfillCovers { _ in try? self.api() }
        XCTAssertEqual(coverRequests.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: coverPath))
    }

    func testFailedBackfillChangesNothingAndIsNotRetriedThisLaunch() async throws {
        let before = try saveOldDownload()
        MockURLProtocolHandler.stubbedError = URLError(.notConnectedToInternet)
        let api = try api()

        await manager.backfillCovers { _ in api }
        await manager.backfillCovers { _ in api }

        XCTAssertEqual(coverRequests.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: coverPath))
        XCTAssertEqual(try store.audiobookDownload(forBook: bookID, accountID: owner), before)
        XCTAssertTrue(try XCTUnwrap(store.audiobookDownload(forBook: bookID, accountID: owner)).allFilesPresent)
    }

    func testBackfillWaitsForTheAccount() async throws {
        try saveOldDownload()
        serve()
        await manager.backfillCovers { _ in nil }     // accounts not read yet
        XCTAssertEqual(coverRequests.count, 0)
        await manager.backfillCovers { _ in try? self.api() }
        XCTAssertEqual(coverRequests.count, 1)
    }

    func testBackfillSkipsADownloadThatHasItsCover() async throws {
        try saveOldDownload()
        try Self.png.write(to: URL(fileURLWithPath: coverPath))
        serve()
        await manager.backfillCovers { _ in try? self.api() }
        XCTAssertEqual(coverRequests.count, 0)
    }

    func testNotAnImageIsNotSaved() async throws {
        try saveOldDownload()
        serve(.init(data: Data("<html>login</html>".utf8)))
        await manager.backfillCovers { _ in try? self.api() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: coverPath))
    }

    /// Where CarPlay reads it, though the files are in `abs/<id>/`.
    func testCopyWithFilesInTheOldFolderGetsItsCoverWhereItIsRead() async throws {
        try saveOldDownload(legacyFolder: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: coverPath).deletingLastPathComponent().path))
        serve()
        await manager.backfillCovers { _ in try? self.api() }
        XCTAssertNotNil(UIImage(contentsOfFile: coverPath))
    }

    func testCopyDeletedDuringTheFetchGetsNoFolder() async throws {
        try saveOldDownload(legacyFolder: true)
        let store = store!, bookID = bookID, owner = owner
        MockURLProtocolHandler.responder = { _ in
            _ = try? store.deleteAudiobookDownload(forBook: bookID, accountID: owner)
            return .init(data: Self.png)
        }
        await manager.backfillCovers { _ in try? self.api() }
        let folder = URL(fileURLWithPath: coverPath).deletingLastPathComponent().path
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
    }

    func testRetryingADownloadFetchesItsMissingCover() async throws {
        try saveOldDownload(status: .failed)
        serve()
        manager.downloadBook(itemID: bookID, title: "Book", author: nil, coverPath: nil, duration: 10,
                             files: [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 10)],
                             chapters: [], via: try api())
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: coverPath) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(UIImage(contentsOfFile: coverPath))
        XCTAssertEqual(coverRequests.count, 1)
    }

    func testStorageTotalCountsBookFilesAndCover() async throws {
        try saveOldDownload()
        let audio = await manager.totalDownloadedBytes()
        XCTAssertEqual(audio, 5)
        try Self.png.write(to: URL(fileURLWithPath: coverPath))
        let withCover = await manager.totalDownloadedBytes()
        XCTAssertEqual(withCover, 5 + Int64(Self.png.count))
    }

    // beads_mobilemusic-nmco — the storage screen lists every status with its size (Android
    // DownloadsViewModel.audiobookItems: observeAll + sizeOf), and its delete takes only that copy.

    func testStorageScreenListsBooksAndEpisodesInEveryStatus() {
        let records = DownloadStatus.allCases.map {
            AudiobookDownloadRecord(id: "b-\($0)", title: "B", status: $0, files: [], chapters: [], createdAt: 0, updatedAt: 0)
        } + [AudiobookDownloadRecord(id: "ep#show#e1", title: "E", status: .downloading, files: [], chapters: [],
                                     createdAt: 0, updatedAt: 0)]
        XCTAssertEqual(DownloadsView.listed(records, episodes: false).map(\.status), DownloadStatus.allCases)
        XCTAssertEqual(DownloadsView.listed(records, episodes: true).map(\.id), ["ep#show#e1"])
    }

    func testRowSizeCountsLandedFilesAndCoverOfAPartialDownload() async throws {
        let record = try saveOldDownload(status: .failed)
        var other = record
        other.accountID = "account-b"
        other.files = [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 10)]  // nothing landed
        try store.upsert(audiobookDownload: other)
        try Self.png.write(to: URL(fileURLWithPath: coverPath))

        let sizes = await manager.audiobookDownloadSizes()
        XCTAssertEqual(sizes[record.downloadKey], 5 + Int64(Self.png.count))
        XCTAssertEqual(sizes[other.downloadKey], 0)
    }

    func testDeletingAFailedPartialDownloadRemovesOnlyThatCopy() throws {
        let record = try saveOldDownload(status: .failed)
        let otherPath = try XCTUnwrap(DownloadManager.bookFilePath(bookID: bookID, accountID: "account-b", ino: "ino"))
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: otherPath).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: URL(fileURLWithPath: otherPath))
        var other = record
        other.accountID = "account-b"
        other.status = .completed
        other.files[0].localPath = DownloadManager.storedPath(for: URL(fileURLWithPath: otherPath))
        try store.upsert(audiobookDownload: other)
        manager.refreshAudiobookDownloads()
        defer { DownloadManager.bookDirectoryURL(bookID: bookID, accountID: "account-b").map { try? FileManager.default.removeItem(at: $0) } }

        manager.deleteDownload(record)

        XCTAssertNil(try store.audiobookDownload(forBook: bookID, accountID: owner))
        XCTAssertFalse(FileManager.default.fileExists(atPath: DownloadManager.bookDirectoryURL(bookID: bookID, accountID: owner)!.path))
        XCTAssertEqual(try store.audiobookDownload(forBook: bookID, accountID: "account-b"), other)
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherPath))
        XCTAssertEqual(manager.audiobookDownloads.map(\.downloadKey), [other.downloadKey])
    }

    func testAudiobookshelfSessionKeepsNoCache() {
        XCTAssertNil(AudiobookshelfAuth.makeDefaultSession().configuration.urlCache, "requests carry the sign-in token")
    }
}
