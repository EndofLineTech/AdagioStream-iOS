import OSLog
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
            XCTAssertEqual(Array(opts.prefix(extra.count)), extra, "caller options preserved")
            XCTAssertEqual(Array(opts.suffix(2)), VLCPlayerOptions.audioOnly, "audio-only flags last")
        }
        XCTAssertEqual(VLCPlayerOptions.make(), VLCPlayerOptions.audioOnly)
    }

    /// libVLC: last occurrence of an option wins, so audio-only flags must come last.
    func testAudioOnlyFlagsOverrideCallerVideoFlags() {
        XCTAssertEqual(Array(VLCPlayerOptions.make(["--video", "--spu"]).suffix(2)), ["--no-video", "--no-spu"])
    }

    /// End-to-end: a real libVLC player built from the builder decodes the
    /// audio track of an A/V file but never decodes or displays a video frame.
    /// Fixture: 3 s 64x48 H.264 testsrc + 440 Hz AAC sine (~10 KB).
    func testAudioOnlyPlayerSkipsVideoDecoding() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "video-av-fixture", withExtension: "mp4"))
        // adummy aout: discards samples without touching the shared AVAudioSession
        // (the default audiounit_ios output would activate/reconfigure it).
        let player = VLCMediaPlayer(options: VLCPlayerOptions.make(["--aout=adummy"]))
        let media = VLCMedia(url: url)
        player.media = media
        player.play()
        defer { player.stop() }

        func pump(until done: () -> Bool, timeout: TimeInterval) {
            let deadline = Date().addingTimeInterval(timeout)
            while !done(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        }
        // 30 s: slow CI runners took >8 s to start decoding (q4v); exits early on success.
        pump(until: { media.statistics.decodedAudio > 0 }, timeout: 30)
        XCTAssertGreaterThan(media.statistics.decodedAudio, 0, "audio must decode")
        // Video and audio ES start together, so a full 2 s past first decoded
        // audio is ample time for a video decoder to have produced frames.
        pump(until: { false }, timeout: 2)
        let stats = media.statistics
        // displayedPictures/hasVideoOut are informational only: with no drawable
        // they read 0/false even when video decodes. decodedVideo is the signal.
        print("VLC stats: decodedAudio=\(stats.decodedAudio) decodedVideo=\(stats.decodedVideo) " +
              "displayedPictures=\(stats.displayedPictures) videoTracks=\(player.numberOfVideoTracks) " +
              "hasVideoOut=\(player.hasVideoOut)")
        XCTAssertEqual(stats.decodedVideo, 0, "video must not decode")
    }

    /// libVLC's error messages name the whole address, login included ("VLC is unable to open the MRL 'http://…'").
    func testLibVLCWritesNoAddressToTheConsole() throws {
        func written(_ options: [String]) throws -> String {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let (start, saved) = (Date(), dup(STDERR_FILENO))
            let fd = open(file.path, O_CREAT | O_RDWR, 0o600)
            dup2(fd, STDERR_FILENO)
            let player = VLCMediaPlayer(options: options)
            player.media = VLCMedia(url: try XCTUnwrap(URL(string: "http://127.0.0.1:1/live/alice/s3cret/1.ts")))
            player.play()
            RunLoop.current.run(until: Date().addingTimeInterval(3))
            player.stop()
            fflush(stderr)
            dup2(saved, STDERR_FILENO)
            close(saved)
            close(fd)
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let system = try store.getEntries(at: store.position(date: start)).map(\.composedMessage)
            return (system + [try String(contentsOf: file, encoding: .utf8)]).joined(separator: "\n")
        }
        // Nothing on stderr or in the system log by default, also not at a higher verbosity (beads_mobilemusic-1l6h).
        XCTAssertFalse(try written(VLCPlayerOptions.make()).contains("s3cret"))
        XCTAssertFalse(try written(VLCPlayerOptions.make(["--verbose=3"])).contains("s3cret"))
        // Last: libVLC keeps writing to syslog once one instance opened it.
        XCTAssertTrue(try written(VLCPlayerOptions.make(["--syslog"])).contains("s3cret"), "this test sees libVLC's messages")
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
            // Each creates its own internal player on a default-options library.
            #"(VLCMediaListPlayer|VLCMediaThumbnailer)\s*(\(|\.\s*(init|self|thumbnailer)\b)"#,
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
                   "VLCLibrary ()", "VLCLibrary.init()", "typealias P = VLCMediaPlayer",
                   "VLCMediaListPlayer()", "VLCMediaListPlayer(options: VLCPlayerOptions.make())",
                   "VLCMediaThumbnailer(media: m, andDelegate: d)",
                   "VLCMediaThumbnailer.thumbnailer(with: m, andDelegate: d)"]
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
