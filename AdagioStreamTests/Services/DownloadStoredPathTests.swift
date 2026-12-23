import XCTest
import GRDB
@testable import AdagioStream

/// gnm.5: `localPath` values are stored relative to Downloads and resolved at read
/// time; legacy absolute rows (old container UUID) are rebased. No DB migration.
final class DownloadStoredPathTests: XCTestCase {

    private var dl: URL { DownloadManager.downloadsDirectory() }
    private let oldContainer =
        "/var/mobile/Containers/Data/Application/00000000-DEAD-BEEF-0000-000000000000/Library/Application Support/AdagioStream"

    private var created: [URL] = []

    override func tearDown() {
        created.forEach { try? FileManager.default.removeItem(at: $0) }
        created = []
        super.tearDown()
    }

    /// Writes `bytes` bytes into Downloads at `name` (relative) and returns the URL.
    private func makeDownloadFile(_ name: String, bytes: Int) throws -> URL {
        let url = dl.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: url)
        created.append(url)
        return url
    }

    private func row(_ id: String, _ path: String) -> DownloadRecord {
        DownloadRecord(id: id, status: .completed, localPath: path, resumeOffset: 0, error: nil,
                       createdAt: 1, updatedAt: 1)
    }

    // MARK: resolve

    func testRelativePathResolvesUnderDownloads() {
        XCTAssertEqual(DownloadManager.resolveStoredPath("trk-1.flac")?.path,
                       dl.appendingPathComponent("trk-1.flac").standardizedFileURL.path)
        XCTAssertEqual(DownloadManager.resolveStoredPath("abs/li_ok/1.audio")?.lastPathComponent, "1.audio")
    }

    func testLegacyAbsolutePathFromOldContainerRebasesToCurrent() {
        let url = DownloadManager.resolveStoredPath(oldContainer + "/Downloads/trk-1.flac")
        XCTAssertEqual(url?.path, dl.appendingPathComponent("trk-1.flac").standardizedFileURL.path)
        let book = DownloadManager.resolveStoredPath(oldContainer + "/Downloads/abs/li_ok/1.audio")
        XCTAssertEqual(book?.path, dl.appendingPathComponent("abs/li_ok/1.audio").standardizedFileURL.path)
    }

    func testCurrentAbsolutePathStillResolves() {
        let current = dl.appendingPathComponent("trk-1.flac")
        XCTAssertEqual(DownloadManager.resolveStoredPath(current.path)?.path, current.standardizedFileURL.path)
    }

    func testTraversalIsRejected() {
        let hostile = [
            oldContainer + "/Downloads/../victim.db",
            oldContainer + "/Downloads/../../x",
            "../victim", "a/../../victim", "..", "", ".",
            "/etc/passwd", "/private/var/mobile/Downloads/../../etc/passwd",
            dl.path + "/../victim",
            "/abs/x.audio", "/Downloads/", "/Downloads/.",
        ]
        for path in hostile {
            XCTAssertNil(DownloadManager.resolveStoredPath(path), "must reject \(path.debugDescription)")
        }
    }

    func testStoredPathIsRelativeAndRoundTrips() {
        let url = DownloadManager.trackFileURL(trackID: "trk-1", suffix: "mp3")!
        XCTAssertEqual(DownloadManager.storedPath(for: url), "trk-1.mp3")
        let book = URL(fileURLWithPath: DownloadManager.bookFilePath(bookID: "li_ok", accountID: nil, ino: "9")!)
        XCTAssertEqual(DownloadManager.storedPath(for: book), "abs/li_ok/9.audio")
        XCTAssertNil(DownloadManager.storedPath(for: URL(fileURLWithPath: "/etc/passwd")))
    }

    func testRemoveStoredFileHandlesRelativeAndRebasedLegacy() throws {
        let a = try makeDownloadFile("gnm5-rel.bin", bytes: 3)
        XCTAssertTrue(DownloadManager.removeStoredFile(atPath: "gnm5-rel.bin"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        let b = try makeDownloadFile("gnm5-legacy.bin", bytes: 3)
        XCTAssertTrue(DownloadManager.removeStoredFile(atPath: oldContainer + "/Downloads/gnm5-legacy.bin"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.path))
        XCTAssertFalse(DownloadManager.removeStoredFile(atPath: oldContainer + "/Downloads/../x"))
    }

    func testLegacyRebaseUsesLastDownloadsSegment() {
        let url = DownloadManager.resolveStoredPath("/var/x/Downloads/y/Downloads/abs/b/1.audio")
        XCTAssertEqual(url?.path, dl.appendingPathComponent("abs/b/1.audio").standardizedFileURL.path)
    }

    func testRemoveStoredFileNeverRemovesADirectory() throws {
        let f = try makeDownloadFile("abs/gnm5dir/1.audio", bytes: 2)
        let dir = f.deletingLastPathComponent()
        for hostile in ["abs/gnm5dir", "abs", oldContainer + "/Downloads/abs/gnm5dir"] {
            XCTAssertFalse(DownloadManager.removeStoredFile(atPath: hostile), hostile)
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.path), hostile)
        }
        // Book-directory removal path is unaffected (it goes via bookDirectoryURL).
        let bookDir = try XCTUnwrap(DownloadManager.bookDirectoryURL(bookID: "gnm5dir", accountID: nil))
        XCTAssertEqual(bookDir.standardizedFileURL.path, dir.standardizedFileURL.path)
        try FileManager.default.removeItem(at: bookDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.path))
    }

    @MainActor
    func testMarkBookFileCompleteStoresRelativeManifestPath() throws {
        let store = try makeInMemoryNavidromeStore()
        let manager = DownloadManager(store: store)
        let file = AudiobookDownloadFile(index: 0, ino: "1", startOffset: 0, duration: 10)
        try store.upsert(audiobookDownload: AudiobookDownloadRecord(
            id: "gnm5mark", title: "T", status: .downloading, files: [file], chapters: [], createdAt: 1, updatedAt: 1))
        // Same composition the URLSession delegate uses (DownloadManager ~1111).
        let dest = URL(fileURLWithPath: try XCTUnwrap(DownloadManager.bookFilePath(bookID: "gnm5mark", accountID: nil, ino: "1")))
        manager.markBookFileComplete(bookID: "gnm5mark", accountID: nil, ino: "1", localPath: DownloadManager.storedPath(for: dest) ?? dest.path)
        let saved = try XCTUnwrap(store.audiobookDownload(forBook: "gnm5mark", accountID: nil))
        XCTAssertEqual(saved.files[0].localPath, "abs/gnm5mark/1.audio")
    }

    // MARK: guarded size reads (item 1)

    func testStoredFileSizeReadsInsideAndRefusesOutside() throws {
        _ = try makeDownloadFile("gnm5-size.bin", bytes: 7)
        XCTAssertEqual(DownloadManager.storedFileSize(atPath: "gnm5-size.bin"), 7)
        XCTAssertEqual(DownloadManager.storedFileSize(atPath: oldContainer + "/Downloads/gnm5-size.bin"), 7)

        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("gnm5-outside.bin")
        try Data(repeating: 1, count: 100).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        XCTAssertNil(DownloadManager.storedFileSize(atPath: outside.path))
        XCTAssertNil(DownloadManager.storedFileSize(atPath: "../gnm5-outside.bin"))
    }

    func testTotalDownloadedBytesIgnoresPathsOutsideDownloads() throws {
        let store = try makeInMemoryNavidromeStore()
        _ = try makeDownloadFile("gnm5-t1.bin", bytes: 10)
        _ = try makeDownloadFile("gnm5-t2.bin", bytes: 20)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("gnm5-big.bin")
        try Data(repeating: 1, count: 1000).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try store.upsert(download: row("a", "gnm5-t1.bin"))                           // relative
        try store.upsert(download: row("b", oldContainer + "/Downloads/gnm5-t2.bin")) // legacy
        try store.upsert(download: row("c", outside.path))                            // hostile
        XCTAssertEqual(try store.totalDownloadedBytes(), 30)
    }

    // MARK: consumers resolve via the one function

    @MainActor
    func testLocalFileURLResolvesRelativeAndLegacyRows() throws {
        let store = try makeInMemoryNavidromeStore()
        let manager = DownloadManager(store: store)
        let f = try makeDownloadFile("gnm5-play.mp3", bytes: 2)
        try store.upsert(download: row("rel", "gnm5-play.mp3"))
        try store.upsert(download: row("old", oldContainer + "/Downloads/gnm5-play.mp3"))
        try store.upsert(download: row("bad", oldContainer + "/Downloads/../gnm5-play.mp3"))
        XCTAssertEqual(manager.localFileURL(forTrackID: "rel")?.standardizedFileURL.path, f.standardizedFileURL.path)
        XCTAssertEqual(manager.localFileURL(forTrackID: "old")?.standardizedFileURL.path, f.standardizedFileURL.path)
        XCTAssertNil(manager.localFileURL(forTrackID: "bad"))
    }

    func testAudiobookFilesResolveRelativeAndLegacy() throws {
        let f = try makeDownloadFile("abs/gnm5book/1.audio", bytes: 2)
        let rel = AudiobookDownloadFile(index: 0, ino: "1", startOffset: 0, duration: 10,
                                        localPath: "abs/gnm5book/1.audio")
        let old = AudiobookDownloadFile(index: 1, ino: "1", startOffset: 10, duration: 10,
                                        localPath: oldContainer + "/Downloads/abs/gnm5book/1.audio")
        let bad = AudiobookDownloadFile(index: 2, ino: "1", startOffset: 20, duration: 10,
                                        localPath: oldContainer + "/Downloads/../abs/gnm5book/1.audio")
        XCTAssertTrue(rel.isPresent)
        XCTAssertTrue(old.isPresent)
        XCTAssertFalse(bad.isPresent)
        let record = AudiobookDownloadRecord(id: "b", title: "T", status: .completed,
                                             files: [rel, old, bad], chapters: [], createdAt: 1, updatedAt: 1)
        let paths = record.timeline().files.map(\.contentPath)
        XCTAssertEqual(paths, [f.standardizedFileURL.path, f.standardizedFileURL.path])
    }

    // MARK: empty-ID row (item 2)

    @MainActor
    func testEmptyIDWritesOneInertFailedRowAndRetryDoesNotLoop() throws {
        let store = try makeInMemoryNavidromeStore()
        let manager = DownloadManager(store: store)
        let api = NavidromeAPI(host: URL(string: "http://navidrome.example.com")!, username: "a", password: "b")
        let track = makeTrack(id: "", title: "Nameless")
        manager.download(track: track, via: api)
        manager.download(track: track, via: api)   // "retry"
        let rows = try store.allDownloads()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].status, .failed)
        XCTAssertEqual(rows[0].error, "Invalid track ID")
        XCTAssertNil(rows[0].localPath)
        XCTAssertTrue(manager.downloads.filter { $0.status == .completed }.isEmpty)
        XCTAssertEqual(minimalTrack(from: rows[0]).title, "Unknown Track")
    }

    @MainActor
    func testNewDownloadRowStoresRelativePath() throws {
        let store = try makeInMemoryNavidromeStore()
        let manager = DownloadManager(store: store)
        let api = NavidromeAPI(host: URL(string: "http://navidrome.example.com")!, username: "a", password: "b")
        manager.download(track: makeTrack(id: "gnm5-new", title: "N"), via: api)
        XCTAssertEqual(try store.download(forTrackID: "gnm5-new")?.localPath, "gnm5-new.audio")
        manager.deleteDownload(trackID: "gnm5-new")
    }
}
