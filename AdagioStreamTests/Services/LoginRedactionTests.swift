import XCTest
@testable import AdagioStream

/// beads_mobilemusic-1l6h. Addresses in the log are cut down to scheme, host and port (`loggedAddress`); the
/// cleaner behind it (`redactCredentials`) takes Android's UrlSanitizerTest texts. All logins are made up.
final class LoginRedactionTests: XCTestCase {
    private let secrets = ["alice", "ALICE", "s3cret", "S3CRET", "cret", "hunter2", "eyJ", "YWxp"]

    private func assertHidden(_ texts: [String], line: UInt = #line) {
        for text in texts {
            let result = DebugLogger.redactCredentials(text)
            for secret in secrets where result.contains(secret) {
                XCTFail("leaked \(secret) in: \(result.prefix(300)), from: \(text.prefix(300))", line: line)
            }
        }
    }

    private func assertBecomes(_ cases: [(String, String)], line: UInt = #line) {
        for (input, expected) in cases {
            XCTAssertEqual(DebugLogger.redactCredentials(input), expected, input, line: line)
        }
    }

    private func assertUnchanged(_ texts: [String], line: UInt = #line) {
        assertBecomes(texts.map { ($0, $0) }, line: line)
    }

    // MARK: - Logged addresses

    func testALoggedAddressIsSchemeHostPortAndAKnownExtension() {
        for (address, expected) in [
            ("http://tv.example:8080/live/alice/s3cret/1.ts", "http://tv.example:8080 (.ts)"),
            ("https://h/list.M3U8?token=s3cret#x", "https://h (.m3u8)"),
            ("https://h/a/alice.s3cret", "https://h"),
            ("https://h/?file=alice.ts", "https://h"),
            ("https://h", "https://h"),
            ("http://[::1]:8080/x.mp3", "http://[::1]:8080 (.mp3)"),
            ("http://alice:hunter2@h:80/x.aac", "http://h:80 (.aac)"),
            ("http://alice@h/x", "http://h"),
            ("http://h:8080/alice/s3#cret/123.ts", "http://h:8080"),
            ("file:///var/mobile/alice.mp3", "file:// (.mp3)"),
            ("adagiostream://oauth?code=s3cret", "adagiostream://oauth"),
            // Where a password ends is unclear, so nothing is kept.
            ("http://alice:8080/s3cret@h/x", "http://***"),
            ("http://alice:s3cret", "http://***"),
            ("mailto:alice", "***"),
            ("/live/alice/s3cret", "***"),
        ] {
            XCTAssertEqual(DebugLogger.loggedAddress(address), expected, address)
            if let url = URL(string: address) { XCTAssertEqual(url.redactedForLog, expected, address) }
            XCTAssertEqual(DebugLogger.redactCredentials(expected), expected)
        }
    }

    func testALoggedErrorNeverCarriesItsAddress() throws {
        let url = try XCTUnwrap(URL(string: "http://h/alice/s3cret/1.ts"))
        let network = NSError(domain: NSURLErrorDomain, code: -1001, userInfo: [
            NSURLErrorFailingURLErrorKey: url, NSURLErrorFailingURLStringErrorKey: url.absoluteString,
            NSLocalizedDescriptionKey: "The request timed out."])
        XCTAssertEqual(network.redactedForLog, "NSURLErrorDomain -1001: The request timed out.")
        XCTAssertEqual(XtreamCodesAPI.APIError.networkError(network).redactedForLog,
                       "networkError(NSURLErrorDomain -1001: The request timed out.)")
        XCTAssertEqual(XtreamCodesAPI.APIError.authenticationFailed.redactedForLog, "authenticationFailed")
        XCTAssertEqual(XtreamCodesAPI.APIError.serverError(statusCode: 502).redactedForLog, "serverError(statusCode: 502)")
        XCTAssertTrue(URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: url]).redactedForLog.hasPrefix("NSURLErrorDomain -1001"))
    }

    /// No log call writes an address, a path or a whole error itself.
    func testEveryLogCallUsesTheHelpers() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let raw = try NSRegularExpression(
            pattern: #"\\\((?:error|String\(describing: \w*[eE]rror\)|[^)\n]*\b(?:absoluteString|lastPathComponent))\)"#)
        var scanned = 0
        for dir in ["AdagioStream", "AdagioStream-tvOS", "ShareExtension"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: repo.appendingPathComponent(dir), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
                for (i, line) in lines.enumerated() where line.contains(".log(") || (i > 0 && lines[i - 1].hasSuffix(".log(")) {
                    scanned += 1
                    let hits = raw.numberOfMatches(in: line, range: NSRange(line.startIndex..., in: line))
                    XCTAssertEqual(hits, 0, "\(file.lastPathComponent):\(i + 1)")
                }
            }
        }
        XCTAssertGreaterThan(scanned, 200)
    }

    // MARK: - The cleaner behind it

    func testAddressesInAText() {
        assertBecomes([
            ("open http://h:8080/alice/s3cret/7.m3u8 failed", "open http://h:8080 (.m3u8) failed"),
            (#"it\u0027s \u003cb\u003e"#, "it's <b>"),
        ])
        assertHidden([
            "http://h/live/alice/s3cret", "http://h//live//alice//s3cret//1.ts", "RTSP://h/ALICE/S3CRET/123.TS",
            "[http://h/alice/s3cret/1,http://h/alice/s3cret/2]", "(http://h/alice/s3cret/123/)", "http://h/a?alice/s3cret",
            "rtsp://alice:p@s3cret@h/s", "http://alice:pw/s3cret@h/x", "http://alice:pw?s3cret@h/x", "http://alice:12#s3cret@h/x",
            // What Android's path patterns missed.
            "http://h:8080/alice/s3#cret/123.ts", "http://h/live/alice/s3?cret/123.ts", "http://h/live/alice/s3 cret/123.ts",
            "http://h/movie/al ice/s3 cret/123.mkv?x=1", "/timeshift/alice/s3 cret/120/2024-01-01:10-00/77.ts",
            // Broken escapes and JSON.
            #"http:\u002f\u002Fh\u002flive\u002falice\u002fs3cret"#, #"http:\\\/\\\/h\\\/alice\\\/s3cret"#,
            #"http://alice\u003as3cret\u0040h/x"#,
            // Gson's ' < > (parity-13i, as Android i950).
            #"\u0027alice:s3cret@h\u0027"#, #"\u003calice:s3cret@h\u003e"#, #"\u003CALICE:S3CRET@h\u003E"#,
            #"\\u0027alice:s3cret@h\\u0027"#,
            "http%3A%2F%2Fh%2Flive%2Falice%2Fs3cret%2F1.ts", "http%253A%252F%252Fh%252Flive%252Falice%252Fs3cret%252F1.ts",
            "http%3A%2F%2Fh%2Falice%2Fs3%20cret%2F123", "http%3A%2F%2Fh%2Falice%2Fs3%0Acret%2F123",
            "bad %zz http%3A%2F%2Fh%2Flive%2Falice%2F%FFs3cret%2F1.ts%", "https%3A%2F%2Falice%3Ahunter2%40h%2Fx",
            "http%3A%5C%2F%5C%2Fh%5C%2Flive%5C%2Falice%5C%2Fs3cret",
            // Swift joins "/" and a combining accent to one Character.
            "http://h/\u{301}alice/\u{301}s3cret/1.ts", "http://h%2F%CC%81alice/s3cret",
        ])
    }

    func testAddressesWithoutAScheme() {
        assertHidden([
            "h:8080/alice/s3cret/123.ts", "GET /alice/s3cret/123.ts HTTP/1.1", "/alice/s3cret/123-hd", "h/alice/s3#cret/123",
            "h/alice//s3cret/123/", "GET /live/alice/s3cret/1.ts HTTP/1.1", "/LIVE/alice/s3cret", "/series/alice/s3 cret/9.mkv",
            "%2Falice%2Fs3cret%2F123", "alice:s3cret@h/stream", "url=alice:p@s3cret@h/x", "(alice:s3cret@h)",
            "alice@corp.example:s3cret@h/x", "a|alice:pw/s3cret@h/x",
        ])
    }

    func testParametersFieldsAndHeaders() {
        assertBecomes([
            ("x?username=alice&action=get", "x?username=***&action=get"),
            ("/rest/ping.view?u=alice&t=abc&s=def&p=enc:7365&id=42", "/rest/ping.view?u=***&t=***&s=***&p=***&id=42"),
            (#"{"username":"alice","password":"s3cret","port":"80"}"#, #"{"username":"***","password":"***","port":"80"}"#),
            (#"{"password":12345}"#, #"{"password":***}"#),
            (#"{"user":{"id":1}}"#, #"{"user":{"id":1}}"#),
            ("Authorization: Bearer eyJabc.def-ghi", "Authorization: Bearer ***"),
        ])
        for name in ["username", "PASSWORD", "passwd", "pass", "pwd", "user", "token", "access_token", "key", "api_key", "apikey",
                     "auth", "sig", "signature", "jsessionid", "X-Plex-Token", "u", "T", "s", "p", "code", "code_verifier",
                     "mac", "pw", "login", "usr", "user_name", "sid", "session", "hash", "st", "jwt"] {
            assertHidden(["x?\(name)=s3cret", "x?a=1&\(name)=s3cret&b=2", "x?a=1&amp;\(name)=s3cret", "x%3F\(name)%3Ds3cret",
                          #"x?a=1\u0026\#(name)\u003ds3cret"#])
        }
        assertHidden([
            #"["Authorization": "Basic YWxpY2U6czNjcmV0"]"#, "Authorization: Basic YWxpY2U6czNjcmV0", "header bearer eyJabc sent",
            #"{"user":{"accessToken": "s3cret"},"refreshToken" : "s3cret"}"#, #"{\"password\":\"s3cret\"}"#,
            #"{"password":"x\"s3cret"}"#, #"{"Password":"a b s3cret"#, #"{"mac":"s3cret","jwt":"s3cret"}"#,
        ])
    }

    func testOrdinaryTextStaysReadable() {
        assertUnchanged([
            "<html>\r\n<head><title>502 Bad Gateway</title></head>\r\n<body>\r\n<center><h1>502 Bad Gateway</h1></center>\r\n"
                + "<hr><center>nginx/1.24.0</center>\r\n</body>\r\n</html>\r\n",
            "Wrong username or password", "Invalid session: sign in again", "Error in callback", "No session",
            "buffer 50% full", "bad %zz escape", "mail bob@example.com", "ssh deploy@example.com:org/repo.git",
            "at 12:34:56.789 ok", "one\ntwo\n\nthree\n", "one\r\ntwo\r\n", "{\n  \"host\": \"h\",\n  \"path\": \"/a/b\"\n}",
            "session=playback/default, outputs=[Speaker], state=playing", "reached end of queue (12/12)", "",
        ])
    }

    // MARK: - Long texts

    /// ICU gives up on some patterns in long texts ("stack overflow"), which must not let a login through.
    func testLongTextsAreFastAndStillHidden() {
        func times(_ text: String, _ length: Int = 500_000) -> String {
            String(repeating: text, count: length / text.utf16.count)
        }
        let inputs = [
            times("a"), times("a "), times("\\"), times("\\/"), times("/1"), "/a/b/1" + times("/"), "/live/a" + times("/"),
            "/a/b/" + times("1"), times("http://h/a/b/1,"), times("a\n"), times("\n"), times("\r\n"), times(" "), times("/live/"),
            times("/live/ "), times("\"password\":\""), "\"password" + times("\\"), "\"password\":\"" + times("s3cret"),
            "\"password\":\"" + times("s3cret "), "\"password\":\"" + times("\\\""), times("http://a:b"), times("://a:b/"),
            times("=a:"), times("a@"), times("a:"), "http://alice:" + times("s3cret") + "@h/x", "/live/alice/" + times("s3cret") + "/1.ts",
            "/alice/" + times("s3cret") + "/1.ts", "x?token=" + times("s3cret"), times("?u="), times("bearer "), times("%2F\n"),
            times("%41"), "%" + times("25"), times("%0"), times("/\u{301}"), times("é/"),
        ]
        for input in inputs {
            let start = Date()
            // As long as a line may get before it's cut. Without its login, which may have lost its stream id.
            let harmless = input.replacingOccurrences(of: "s3cret", with: "secr3t").replacingOccurrences(of: "alice", with: "a")
            let uncut = String(String.UnicodeScalarView(harmless.unicodeScalars.prefix(15_900)))
            assertHidden([input, input + " /live/alice/s3cret/1.ts?token=hunter2", input + "/alice/s3cret/123",
                          uncut + " /live/alice/s3cret/1.ts?token=hunter2", uncut + "/alice/s3cret/123"])
            // Five texts in a debug build. A pattern that grows faster than the text takes minutes.
            XCTAssertLessThan(Date().timeIntervalSince(start), 10, String(input.prefix(20)))
        }
    }

    func testALongLineIsCutAtASpaceAndTheNextLineStays() {
        let long = String(repeating: "word ", count: 10_000)
        let result = DebugLogger.redactCredentials(long + "\nnext line")
        XCTAssertTrue(result.hasPrefix("word word "))
        XCTAssertTrue(result.hasSuffix("\nnext line"))
        XCTAssertLessThan(result.count, long.count)
    }

    func testAPatternThatGivesUpHidesTheText() throws {
        let failing = try NSRegularExpression(pattern: "(?:a|b)*")
        let text = String(repeating: "a", count: 500_000)
        XCTAssertEqual(DebugLogger.replace(failing, in: text) { $0[0] }, "***")
    }

    // MARK: - Exported addresses

    /// Scheme, host and port, and the last path segment if it's a stream number. The rest is `***`.
    func testAnExportedAddressKeepsWhatAnImportNeeds() {
        for (address, expected) in [
            ("http://h:8080/live/alice/s3cret/12.ts", "http://h:8080/***/12.ts"),
            ("http://h/Movie/alice/s3cret/12.mkv", "http://h/***/12.mkv"),
            ("http://h/timeshift/alice/s3cret/120/2024/77.ts", "http://h/***/77.ts"),
            ("http://h:8080/alice/s3cret/123", "http://h:8080/***/123"),
            ("http://h/tv/alice/s3cret/123-hd/", "http://h/***"),
            ("http://alice:hunter2@h/x.mp3", "http://***@h/***"),
            ("http://alice:hunter2@h/12", "http://***@h/12"),
            ("http://h/get.php?username=alice&password=s3cret&type=m3u_plus&output=ts", "http://h/***?***"),
            ("http://h/x.m3u8?mac=alice&station=5&url=http%3A%2F%2Fh%2Flive%2Falice", "http://h/***?***"),
            ("http://h/live/alice/s3/cret/123.ts", "http://h/***/123.ts"),
            ("http://h/live/jazz.mp3", "http://h/***"),
            ("https://h/proxy/http://alice:hunter2@x/a.mp3", "https://***"),
            ("http://h:8080/alice/s3#cret/123.ts", "http://h:8080/***#***"),
            ("http://h:8080/alice/s3?cret/123.ts", "http://h:8080/***?***"),
            ("https://radio.example/radio/8000/a%20b.mp3", "https://radio.example/***"),
            ("https://art.example/image/thumb/a/600x600bb.jpg", "https://art.example/***"),
            ("http://h:8080", "http://h:8080"),
            ("http://h/", "http://h"),
            ("http://h/alice", "http://h/***"),
            ("http://h/alice/s3.cret", "http://h/***"),
            // Review of PR #57: logins outside Xtream's stream shapes, and query items without a name.
            ("http://h/playlist/alice/s3cret/m3u_plus?output=ts", "http://h/***?***"),
            ("http://h/alice/s3cret/0123abc.ts", "http://h/***"),
            ("http://h/secretTokenABC.ts", "http://h/***"),
            ("http://h/alice_s3cret.m3u8", "http://h/***"),
            ("http://h/eyJhbGciOiJIUzI1NiJ9.png", "http://h/***"),
            ("http://h/alice/a?b=s3cret/123.ts", "http://h/***?***"),
            ("http://h/live/alice/a?b=s3cret/123.ts", "http://h/***?***"),
            ("http://h/1.ts?a=1&alice:s3cret@h", "http://***"),
            ("http://h/1.ts?a=1&=http://alice:s3cret@h", "http://***"),
            ("http://h/1.ts?a=1&http%3A%2F%2Falice%3As3cret%40h", "http://h/1.ts?***"),
            // A password starting with digits, then an unencoded / ? or #, makes the user name look like the host.
            ("http://alice:2024/summer@h.example/list.m3u", "http://***"),
            ("http://alice:1234?x@h/1.ts", "http://***"),
            ("http://alice:99/pw@h:8080/live/x/y/12.ts", "http://***"),
        ] {
            let result = DataExportService.exportableAddress(address)
            XCTAssertEqual(result, expected, address)
            XCTAssertNotNil(URL(string: result), result)
            XCTAssertEqual(DataExportService.exportableAddress(result), result)
        }
        XCTAssertEqual(DataExportService.exportableAddress("http://alice:s3/cret@h/x"), "***")
    }

    // MARK: - The shared copy of the log

    func testTheSharedLogHidesLoginsWrittenByOlderVersions() async throws {
        let log = DebugLogger.shared
        log.logCritical("marker-1l6h")
        let handle = try FileHandle(forWritingTo: log.logFileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("[old] http:\\/\\/h\\/alice\\/s3cret\\/123-hd end-1l6h\n".utf8 + [0xFF, 0x0A]))
        try handle.close()

        let made = await log.shareableLogFile()
        let copy = try XCTUnwrap(made)
        defer { try? FileManager.default.removeItem(at: copy) }

        XCTAssertNotEqual(copy, log.logFileURL)
        let text = try String(contentsOf: copy, encoding: .utf8)
        XCTAssertTrue(text.contains("marker-1l6h"))
        XCTAssertTrue(text.contains("end-1l6h"))
        XCTAssertFalse(text.contains("alice"))
        XCTAssertFalse(text.contains("s3cret"))
        log.clearLogs()
        _ = log.isEnabled // waits for the log's queue
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        let none = await log.shareableLogFile()
        XCTAssertNil(none)
    }
}
