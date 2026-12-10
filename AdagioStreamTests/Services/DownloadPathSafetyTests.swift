import XCTest
@testable import AdagioStream

/// gnm.2: server-supplied IDs must never escape the downloads directory.
final class DownloadPathSafetyTests: XCTestCase {

    private let hostile = ["../x", "a/../../b", "..", ".", "", "/abs", "a/b", "a\\b", "x\0y", "%2e%2e"]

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

    func testTrackFileURLRejectsHostileIDs() {
        for id in hostile {
            XCTAssertNil(DownloadManager.trackFileURL(trackID: id, suffix: "mp3"), "\(id.debugDescription)")
        }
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

    func testBookPathsRejectHostileIDs() {
        for id in hostile {
            XCTAssertNil(DownloadManager.bookDirectoryURL(bookID: id), "book \(id.debugDescription)")
            XCTAssertNil(DownloadManager.bookFilePath(bookID: id, ino: "123"), "book \(id.debugDescription)")
            XCTAssertNil(DownloadManager.bookFilePath(bookID: "li_ok", ino: id), "ino \(id.debugDescription)")
        }
    }

    func testBookFilePathValidMatchesLegacyPath() {
        let expected = DownloadManager.downloadsDirectory()
            .appendingPathComponent("abs", isDirectory: true)
            .appendingPathComponent("li_ok", isDirectory: true)
            .appendingPathComponent("12345.audio").path
        XCTAssertEqual(DownloadManager.bookFilePath(bookID: "li_ok", ino: "12345"), expected)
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
}
