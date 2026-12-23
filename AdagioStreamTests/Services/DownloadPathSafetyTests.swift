import XCTest
@testable import AdagioStream

/// gnm.2: server-supplied IDs must never escape the downloads directory.
final class DownloadPathSafetyTests: XCTestCase {

    private let hostile = ["../x", "a/../../b", "..", ".", "", "/abs", "a/b", "a\\b", "x\0y", "%2e%2e"]
    private let unusual = ["tr:1", "a+b=c", "has space", "%2e%2e%2f"]

    func testSafePathComponentRejectsTraversal() {
        for id in hostile {
            XCTAssertNil(DownloadManager.safePathComponent(id), "should reject \(id.debugDescription)")
        }
    }

    func testSafePathComponentAcceptsRealWorldIDs() {
        let ok = ["a1b2c3d4", "li_abc123", "123e4567-e89b-12d3-a456-426614174000",
                  "ep#show-1#ep-2", "12345", "a.b-c_d", "mp3"]
        for id in ok {
            XCTAssertEqual(DownloadManager.safePathComponent(id), id)
        }
    }

    func testTrackFileURLRefusesOnlyEmptyID() {
        XCTAssertNil(DownloadManager.trackFileURL(trackID: "", suffix: "mp3"))
    }

    func testTrackFileURLValidMatchesLegacyPath() {
        let url = DownloadManager.trackFileURL(trackID: "trk-1", suffix: "flac")
        XCTAssertEqual(url, DownloadManager.downloadsDirectory().appendingPathComponent("trk-1.flac"))
    }

    func testBadSuffixFallsBackToAudio() {
        for suffix in ["mp3/../../x", "../x", "", "a/b", ".."] {
            let url = DownloadManager.trackFileURL(trackID: "trk-1", suffix: suffix)
            XCTAssertEqual(url?.lastPathComponent, "trk-1.audio", "suffix \(suffix.debugDescription)")
            XCTAssertTrue(DownloadManager.isInsideDownloads(url!))
        }
        XCTAssertEqual(DownloadManager.trackFileURL(trackID: "t", suffix: nil)?.lastPathComponent, "t.audio")
    }

    func testBookPathsRefuseOnlyEmptyIDs() {
        XCTAssertNil(DownloadManager.bookDirectoryURL(bookID: "", accountID: nil))
        XCTAssertNil(DownloadManager.bookFilePath(bookID: "", accountID: nil, ino: "123"))
        XCTAssertNil(DownloadManager.bookFilePath(bookID: "li_ok", accountID: nil, ino: ""))
    }

    func testBookFilePathValidMatchesLegacyPath() {
        let expected = DownloadManager.downloadsDirectory()
            .appendingPathComponent("abs", isDirectory: true)
            .appendingPathComponent("li_ok", isDirectory: true)
            .appendingPathComponent("12345.audio").path
        XCTAssertEqual(DownloadManager.bookFilePath(bookID: "li_ok", accountID: nil, ino: "12345"), expected)
    }

    func testIsInsideDownloads() {
        let dl = DownloadManager.downloadsDirectory()
        XCTAssertTrue(DownloadManager.isInsideDownloads(dl.appendingPathComponent("a.mp3")))
        XCTAssertFalse(DownloadManager.isInsideDownloads(dl))
        XCTAssertFalse(DownloadManager.isInsideDownloads(dl.appendingPathComponent("../victim")))
        XCTAssertFalse(DownloadManager.isInsideDownloads(URL(fileURLWithPath: dl.path + "-evil/x")))
        XCTAssertFalse(DownloadManager.isInsideDownloads(URL(fileURLWithPath: "/etc/passwd")))
    }

    func testResumeDataURLCannotEscape() {
        let dir = DownloadManager.resumeDataDirectory().standardizedFileURL.path
        for id in hostile {
            let p = DownloadManager.resumeDataURL(forTrackID: id).standardizedFileURL.path
            XCTAssertTrue(p.hasPrefix(dir + "/"), "\(id.debugDescription) -> \(p)")
        }
    }

    // MARK: round 2: deterministic mapping, guarded deletes, music/book routing

    func testSafeFileNameLegacyIdentityAndHashing() {
        XCTAssertEqual(DownloadManager.safeFileName("ep#s#e"), "ep#s#e")
        XCTAssertNil(DownloadManager.safeFileName(""))
        for id in hostile.filter({ !$0.isEmpty }) + unusual {
            let n = DownloadManager.safeFileName(id)
            XCTAssertNotNil(n, id)
            XCTAssertEqual(n, DownloadManager.safeFileName(id), "deterministic")
            XCTAssertNotNil(DownloadManager.safePathComponent(n!), "\(id) -> \(n!)")
        }
        XCTAssertNotEqual(DownloadManager.safeFileName("a:b"), DownloadManager.safeFileName("a+b"))
    }

    func testUnusualTrackIDsMapInsideDownloads() {
        for id in hostile.filter({ !$0.isEmpty }) + unusual {
            let url = DownloadManager.trackFileURL(trackID: id, suffix: "mp3")
            XCTAssertNotNil(url, id)
            XCTAssertTrue(DownloadManager.isInsideDownloads(url!), id)
            XCTAssertEqual(url!.deletingLastPathComponent().standardizedFileURL.path,
                           DownloadManager.downloadsDirectory().standardizedFileURL.path, id)
            XCTAssertNotNil(DownloadManager.bookFilePath(bookID: "li_ok", accountID: nil, ino: id), id)
            XCTAssertNotNil(DownloadManager.bookDirectoryURL(bookID: id, accountID: nil), id)
        }
        XCTAssertNil(DownloadManager.trackFileURL(trackID: "", suffix: "mp3"))
        XCTAssertNil(DownloadManager.bookFilePath(bookID: "li_ok", accountID: nil, ino: ""))
    }

    func testResumeDataURLDistinctForDistinctUnusualIDs() {
        XCTAssertNotEqual(DownloadManager.resumeDataURL(forTrackID: "a:b"),
                          DownloadManager.resumeDataURL(forTrackID: "a+b"))
        XCTAssertEqual(DownloadManager.resumeDataURL(forTrackID: "trk-1").lastPathComponent, "trk-1.resumedata")
    }

    func testHashSignInRoundTripsThroughFileURL() {
        let dir = DownloadManager.bookDirectoryURL(bookID: "ep#s#e", accountID: nil)!
        XCTAssertEqual(URL(fileURLWithPath: dir.path).path, dir.path)
        XCTAssertTrue(dir.path.hasSuffix("/abs/ep#s#e"))
        let p = DownloadManager.bookFilePath(bookID: "ep#s#e", accountID: nil, ino: "i#1")!
        XCTAssertEqual(URL(fileURLWithPath: p).path, p)
        XCTAssertTrue(p.hasSuffix("/abs/ep#s#e/i#1.audio"))
        XCTAssertTrue(DownloadManager.isInsideDownloads(URL(fileURLWithPath: p)))
    }

    func testPercentDecodedTraversalInoIsMappedSafely() {
        let desc = DownloadManager.bookTaskDescription(bookID: "li_ok", accountID: "account-a", ino: "../../x")
        let parsed = DownloadManager.parseBookTaskDescription(desc)!
        XCTAssertEqual(parsed.ino, "../../x")
        let p = DownloadManager.bookFilePath(bookID: parsed.bookID, accountID: nil, ino: parsed.ino)!
        XCTAssertTrue(DownloadManager.isInsideDownloads(URL(fileURLWithPath: p)))
        let raw = DownloadManager.parseBookTaskDescription("abs#li_ok#%2e%2e%2f")!
        XCTAssertEqual(raw.ino, "../")
        XCTAssertTrue(DownloadManager.isInsideDownloads(URL(fileURLWithPath: DownloadManager.bookFilePath(bookID: raw.bookID, accountID: nil, ino: raw.ino)!)))
    }

    func testMusicTrackIDLookingLikeBookNeverParsesAsBook() {
        for id in ["abs#li_victim#123", "abs#x#y#z", "plain"] {
            let desc = DownloadManager.musicTaskDescription(trackID: id)
            XCTAssertNil(DownloadManager.parseBookTaskDescription(desc), id)
            XCTAssertEqual(DownloadManager.trackID(fromTaskDescription: desc), id)
        }
        // Legacy raw descriptions still resolve to themselves.
        XCTAssertEqual(DownloadManager.trackID(fromTaskDescription: "trk-1"), "trk-1")
    }

    func testRemoveStoredFileSkipsOutsidePath() throws {
        let victim = FileManager.default.temporaryDirectory.appendingPathComponent("victim-\(UUID().uuidString)")
        try Data("x".utf8).write(to: victim)
        defer { try? FileManager.default.removeItem(at: victim) }
        XCTAssertFalse(DownloadManager.removeStoredFile(atPath: victim.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
        let dl = DownloadManager.downloadsDirectory()
        XCTAssertFalse(DownloadManager.removeStoredFile(atPath: dl.appendingPathComponent("../victim").path))
    }

    func testStoreDeletesSkipUnsafeStoredPaths() throws {
        let store = try makeInMemoryNavidromeStore()
        let victim = FileManager.default.temporaryDirectory.appendingPathComponent("victim-\(UUID().uuidString)")
        try Data("x".utf8).write(to: victim)
        defer { try? FileManager.default.removeItem(at: victim) }
        let now = 1_700_000_000
        try store.upsert(download: DownloadRecord(id: "t", status: .completed, localPath: victim.path,
                                                  resumeOffset: 0, error: nil, createdAt: now, updatedAt: now))
        try store.deleteAllDownloads()
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path), "deleteAllDownloads")

        let rec = AudiobookDownloadRecord(
            id: "b", title: "B", author: nil, coverPath: nil, duration: 1, status: .completed,
            files: [AudiobookDownloadFile(index: 0, ino: "1", startOffset: 0, duration: 1, localPath: victim.path)],
            chapters: [], error: nil, createdAt: now, updatedAt: now)
        try store.upsert(audiobookDownload: rec)
        XCTAssertFalse(rec.allFilesPresent, "unsafe path must not count as present")
        XCTAssertTrue(rec.timeline().files.isEmpty, "unsafe path excluded from timeline")
        try store.deleteAudiobookDownload(forBook: "b", accountID: nil)
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path), "deleteAudiobookDownload")
    }

    @MainActor
    func testLocalFileURLTreatsUnsafeStoredPathAsNotDownloaded() throws {
        let store = try makeInMemoryNavidromeStore()
        let manager = DownloadManager(store: store)
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("loc-\(UUID().uuidString)")
        try Data("x".utf8).write(to: f)
        defer { try? FileManager.default.removeItem(at: f) }
        try store.upsert(download: DownloadRecord(id: "t", status: .completed, localPath: f.path,
                                                  resumeOffset: 0, error: nil, createdAt: 1, updatedAt: 1))
        XCTAssertNil(manager.localFileURL(forTrackID: "t"))
    }

    @MainActor
    func testEmptyIDRefusalWritesFailedRowWithError() throws {
        let store = try makeInMemoryNavidromeStore()
        let manager = DownloadManager(store: store)
        let api = NavidromeAPI(host: URL(string: "http://navidrome.example.com")!, username: "a", password: "b")
        manager.download(track: Track(id: "", albumId: "a", artistId: "b", title: "t", updatedAt: 0), via: api)
        let row = try store.download(forTrackID: "")
        XCTAssertEqual(row?.status, .failed)
        XCTAssertNil(row?.localPath)
        XCTAssertNotNil(row?.error)
    }

    @MainActor
    func testUnusualIDDownloadsToSafeStoredPath() throws {
        let store = try makeInMemoryNavidromeStore()
        let manager = DownloadManager(store: store)
        let api = NavidromeAPI(host: URL(string: "http://navidrome.example.com")!, username: "a", password: "b")
        for id in unusual + ["ep#show#1"] {
            manager.download(track: Track(id: id, albumId: "a", artistId: "b", title: "t", updatedAt: 0), via: api)
            let row = try XCTUnwrap(store.download(forTrackID: id), id)
            XCTAssertNotEqual(row.status, .failed, id)
            let stored = try XCTUnwrap(row.localPath, id)
            let resolved = try XCTUnwrap(DownloadManager.resolveStoredPath(stored), id)
            let root = DownloadManager.downloadsDirectory().standardizedFileURL.path + "/"
            XCTAssertFalse(stored.hasPrefix("/"), "stored must be relative: \(stored)")   // gnm.5
            XCTAssertFalse(stored.contains(".."), id)
            XCTAssertEqual(stored, String(resolved.path.dropFirst(root.count)), id)
            let name = try XCTUnwrap(DownloadManager.safeFileName(id))
            XCTAssertEqual(stored, "\(name).audio", id)   // hashed ids pin to x-<hex>.audio
            manager.deleteDownload(trackID: id)
        }
    }
}
