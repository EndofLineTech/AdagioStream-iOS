import XCTest
import VLCKitSPM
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

    /// End-to-end: a real libVLC player built from the builder decodes the
    /// audio track of an A/V file but never decodes or displays a video frame.
    /// Fixture: 3 s 64x48 H.264 testsrc + 440 Hz AAC sine (~10 KB).
    func testAudioOnlyPlayerSkipsVideoDecoding() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "video-av-fixture", withExtension: "mp4"))
        let player = VLCMediaPlayer(options: VLCPlayerOptions.make())
        let media = VLCMedia(url: url)
        player.media = media
        player.play()
        defer { player.stop() }

        // Video and audio ES start together, so 2 s past first decoded audio
        // is ample time for a video decoder to have produced frames.
        let deadline = Date().addingTimeInterval(8)
        var firstAudio: Date?
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            if firstAudio == nil, media.statistics.decodedAudio > 0 { firstAudio = Date() }
            if let firstAudio, Date().timeIntervalSince(firstAudio) > 2 { break }
        }
        let stats = media.statistics
        print("VLC stats: decodedAudio=\(stats.decodedAudio) decodedVideo=\(stats.decodedVideo) " +
              "displayedPictures=\(stats.displayedPictures) videoTracks=\(player.numberOfVideoTracks) " +
              "hasVideoOut=\(player.hasVideoOut)")
        XCTAssertGreaterThan(stats.decodedAudio, 0, "audio must decode")
        XCTAssertEqual(stats.decodedVideo, 0, "video must not decode")
        XCTAssertEqual(stats.displayedPictures, 0, "no pictures displayed")
    }

    // Every VLCMediaPlayer construction must be exactly `VLCMediaPlayer(options: VLCPlayerOptions.make…`;
    // VLCLibrary must never be instantiated directly, and neither type may be aliased.
    // ponytail: regex over comment-stripped source, not a parser; a deliberate
    // runtime bypass (NSClassFromString, ObjC) still slips through.
    static let forbidden: NSRegularExpression = {
        let alternatives = [
            #"VLCMediaPlayer\s*\((?!\s*options\s*:\s*VLCPlayerOptions\s*\.\s*make\b)"#,
            #"VLCMediaPlayer\s*\.\s*(init|self)\b"#,
            #"VLCLibrary\s*(\(|\.\s*(init|self)\b)"#,
            #"typealias\s+\w+\s*=\s*(VLCMediaPlayer|VLCLibrary)\b"#,
        ]
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(pattern: alternatives.joined(separator: "|"))
    }()

    static func violations(in source: String) -> [String] {
        // Strip comments first so prose mentioning the types doesn't trip the scan.
        let code = source
            .replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"//[^\n]*"#, with: "", options: .regularExpression)
        let range = NSRange(code.startIndex..., in: code)
        return forbidden.matches(in: code, range: range).map { (code as NSString).substring(with: $0.range) }
    }

    func testScannerCatchesBypasses() {
        let bad = ["VLCMediaPlayer()", "VLCMediaPlayer ( )", "VLCMediaPlayer(\n  options: [\"--x\"])",
                   "VLCMediaPlayer(options: opts)", "VLCMediaPlayer(library: lib)",
                   "VLCMediaPlayer.init()", "let t = VLCMediaPlayer.self", "VLCLibrary(options: [])",
                   "VLCLibrary ()", "VLCLibrary.init()", "typealias P = VLCMediaPlayer"]
        for snippet in bad { XCTAssertFalse(Self.violations(in: snippet).isEmpty, snippet) }
        let good = ["VLCMediaPlayer(options: VLCPlayerOptions.make())",
                    "VLCMediaPlayer(\n options:\n VLCPlayerOptions.make(opts))",
                    "// VLCMediaPlayer()", "/* VLCLibrary() */", "var p: VLCMediaPlayer", "VLCLibrary.shared()"]
        for snippet in good { XCTAssertEqual(Self.violations(in: snippet), [], snippet) }
    }

    /// Guard: no creation site in any app target (iOS, tvOS, share extension) bypasses the builder.
    func testAllPlayerCreationGoesThroughBuilder() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var scanned = 0
        for dir in ["AdagioStream", "AdagioStream-tvOS", "ShareExtension"] {
            let root = repo.appendingPathComponent(dir)
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
                .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            XCTAssertFalse(files.isEmpty, dir)
            for file in files {
                scanned += 1
                let hits = Self.violations(in: try String(contentsOf: file, encoding: .utf8))
                XCTAssertEqual(hits, [], "\(dir)/\(file.lastPathComponent)")
            }
        }
        XCTAssertGreaterThan(scanned, 100)
    }
}
