import XCTest
@testable import AdagioStream

/// beads_mobilemusic-gnm.3: the export has no importer (write-only data
/// portability dump), so M3U URLs carrying credentials are redacted.
final class DataExportServiceTests: XCTestCase {
    func testExportedM3UURLDropsCredentials() {
        let q = DataExportService.exportableM3UURL(URL(string: "http://h.example:8080/get.php?username=alice&password=sesame&type=m3u")!)
        XCTAssertFalse(q.contains("alice"))
        XCTAssertFalse(q.contains("sesame"))
        XCTAssertTrue(q.contains("h.example:8080"))
        let u = DataExportService.exportableM3UURL(URL(string: "https://bob:hunter2@h.example/list.m3u")!)
        XCTAssertFalse(u.contains("bob"))
        XCTAssertFalse(u.contains("hunter2"))
        let p = DataExportService.exportableM3UURL(URL(string: "http://h.example:8080/movie/alice/sesame/42.mkv")!)
        XCTAssertFalse(p.contains("alice"))
        XCTAssertFalse(p.contains("sesame"))
    }

    func testExportedM3UURLKeepsPlainURL() {
        XCTAssertEqual(DataExportService.exportableM3UURL(URL(string: "https://cdn.example.com/lists/radio.m3u")!),
                       "https://cdn.example.com/lists/radio.m3u")
    }
}
