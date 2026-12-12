import XCTest
@testable import AdagioStream

final class VLCPlayerOptionsTests: XCTestCase {
    func testBuilderAlwaysIncludesAudioOnlyFlags() {
        // Covers every retirePlayer call shape: none, caching-only, caching + reconnect.
        let cases: [[String]] = [[], ["--network-caching=8000"],
                                 ["--network-caching=8000", "--live-caching=8000", "--http-reconnect"]]
        for extra in cases {
            let opts = VLCPlayerOptions.make(extra)
            XCTAssertTrue(opts.contains("--no-video"), "\(extra)")
            XCTAssertTrue(opts.contains("--no-spu"), "\(extra)")
            XCTAssertEqual(Array(opts.suffix(extra.count)), extra, "caller options preserved")
        }
        XCTAssertEqual(VLCPlayerOptions.make(), VLCPlayerOptions.audioOnly)
    }

    /// Guard: no creation site may bypass the builder with an option-less player.
    func testNoOptionlessPlayerCreationInSources() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("AdagioStream")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        for f in files {
            let text = try String(contentsOf: f, encoding: .utf8)
            for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let l = line.trimmingCharacters(in: .whitespaces)
                if l.hasPrefix("//") { continue }
                let at = "\(f.lastPathComponent):\(n + 1)"
                XCTAssertFalse(l.contains("VLCMediaPlayer()"), at)
                if l.contains("VLCMediaPlayer(options:") {
                    XCTAssertTrue(l.contains("VLCPlayerOptions.make"), at)
                }
                XCTAssertFalse(l.contains("VLCLibrary(") || l.contains("VLCLibrary.init"), at)
            }
        }
    }
}
