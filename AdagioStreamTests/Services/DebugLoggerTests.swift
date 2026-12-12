import XCTest
@testable import AdagioStream

final class DebugLoggerTests: XCTestCase {
    func testRedactsXCStreamURL() {
        let input = #"play() channel="CNN" url=https://tv.example.com:8080/live/myuser/mypass/12345.ts"#
        let result = DebugLogger.redactCredentials(input)
        XCTAssertFalse(result.contains("tv.example.com"))
        XCTAssertFalse(result.contains("myuser"))
        XCTAssertFalse(result.contains("mypass"))
        XCTAssertTrue(result.contains("12345.ts"))
    }

    func testRedactsXCApiURL() {
        let input = "fetching https://tv.example.com/player_api.php?username=admin&password=secret&action=get_live"
        let result = DebugLogger.redactCredentials(input)
        XCTAssertFalse(result.contains("tv.example.com"))
        XCTAssertFalse(result.contains("admin"))
        XCTAssertFalse(result.contains("secret"))
        XCTAssertTrue(result.contains("action=get_live"))
    }

    func testDoesNotRedactNonXCURLs() {
        let input = "fetching https://cdn.example.com/images/logo.png"
        let result = DebugLogger.redactCredentials(input)
        XCTAssertEqual(input, result)
    }

    // Review #3: a URL with userinfo (https://user:pass@host) must not leak the
    // credentials into the log (ABS discovery logs the typed host on failure).
    func testRedactsURLUserinfo() {
        let input = "ABS discovery failed for https://alice:hunter2@abs.example.com/status: timeout"
        let result = DebugLogger.redactCredentials(input)
        XCTAssertFalse(result.contains("alice"))
        XCTAssertFalse(result.contains("hunter2"))
        XCTAssertTrue(result.contains("abs.example.com"))
        XCTAssertTrue(result.contains("***@"))
    }

    func testRedactsSubsonicQueryParams() {
        // Subsonic API URL with token auth: u= username, t= token, s= salt
        let tokenInput = "https://music.example.com/rest/stream?u=alice&t=abc123&s=saltydog&id=42&v=1.16.1&c=AdagioStream"
        let tokenResult = DebugLogger.redactCredentials(tokenInput)
        XCTAssertFalse(tokenResult.contains("alice"), "u= (username) must be redacted")
        XCTAssertFalse(tokenResult.contains("abc123"), "t= (token) must be redacted")
        XCTAssertFalse(tokenResult.contains("saltydog"), "s= (salt) must be redacted")
        // Non-sensitive params must survive
        XCTAssertTrue(tokenResult.contains("id=42"))
        XCTAssertTrue(tokenResult.contains("v=1.16.1"))
        XCTAssertTrue(tokenResult.contains("c=AdagioStream"))
    }

    func testRedactsSubsonicLegacyPasswordParam() {
        // Subsonic legacy auth: p= plain/hex password
        let legacyInput = "https://music.example.com/rest/ping?u=bob&p=enc:68656c6c6f&v=1.16.1&c=AdagioStream"
        let legacyResult = DebugLogger.redactCredentials(legacyInput)
        XCTAssertFalse(legacyResult.contains("bob"), "u= must be redacted")
        XCTAssertFalse(legacyResult.contains("68656c6c6f"), "p= (legacy password) must be redacted")
        XCTAssertTrue(legacyResult.contains("v=1.16.1"))
        XCTAssertTrue(legacyResult.contains("c=AdagioStream"))
    }

    func testRedactsABSTokenParam() {
        // ymf.3: ABS stream/cover URLs carry a live JWT in ?token=.
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1In0.sig"
        let input = "Media parsed: url=https://abs.example.com/audiobookshelf/s/item/abc/track.m4b?token=\(jwt)&width=400"
        let result = DebugLogger.redactCredentials(input)
        XCTAssertFalse(result.contains(jwt), "token= (ABS access token) must be redacted")
        XCTAssertTrue(result.contains("token=***"))
        XCTAssertTrue(result.contains("width=400"), "non-credential params must survive")

        // token= mid-query (after another param) must also be redacted.
        let mid = "url=https://abs.example.com/audiobookshelf/api/items/abc/cover?width=400&token=\(jwt)"
        let midResult = DebugLogger.redactCredentials(mid)
        XCTAssertFalse(midResult.contains(jwt), "mid-query token must be redacted")
        XCTAssertTrue(midResult.contains("token=***"))
    }

    /// Exercises the persistent-FileHandle append path plus rotation: writes
    /// past the 2 MB threshold and confirms the file rolls over into
    /// adagiostream-debug-prev.log rather than growing unbounded.
    func testWriteAndRotate() {
        let logger = DebugLogger.shared
        let wasEnabled = logger.isEnabled
        logger.isEnabled = true
        logger.clearLogs()
        // clearLogs() and log() are both dispatched onto DebugLogger's serial
        // queue; round-trip through it once to know clearLogs finished before
        // we start writing.
        let clearedExpectation = expectation(description: "cleared")
        DispatchQueue(label: "test-sync").async { clearedExpectation.fulfill() }
        wait(for: [clearedExpectation], timeout: 1)

        let line = String(repeating: "x", count: 1024)
        for _ in 0..<2100 { // ~2100 KB, past the 2 MB rotation threshold
            logger.log(line)
        }

        let rotatedExpectation = expectation(description: "rotated")
        DispatchQueue(label: "test-sync-2").async { rotatedExpectation.fulfill() }
        wait(for: [rotatedExpectation], timeout: 5)

        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let prevLog = docs.appendingPathComponent("adagiostream-debug-prev.log")
        XCTAssertTrue(fm.fileExists(atPath: prevLog.path), "expected rotation to produce a previous log file")

        logger.clearLogs()
        logger.isEnabled = wasEnabled
    }

    // beads_mobilemusic-gnm.3: Xtream path credentials without /live/.
    func testRedactsXtreamBarePathCredentials() {
        let r = DebugLogger.redactCredentials("url=http://tv.example.com:8080/alice/sesame/12345.ts ok")
        XCTAssertFalse(r.contains("alice"))
        XCTAssertFalse(r.contains("sesame"))
        XCTAssertTrue(r.contains("tv.example.com:8080"))
        XCTAssertTrue(r.contains("12345.ts"))
        let noExt = DebugLogger.redactCredentials("http://tv.example.com/alice/sesame/12345")
        XCTAssertFalse(noExt.contains("alice"))
        XCTAssertFalse(noExt.contains("sesame"))
    }

    func testRedactsXtreamMovieAndSeriesPathCredentials() {
        for kind in ["movie", "series"] {
            let r = DebugLogger.redactCredentials("http://tv.example.com:8080/\(kind)/alice/sesame/99.mkv")
            XCTAssertFalse(r.contains("alice"), kind)
            XCTAssertFalse(r.contains("sesame"), kind)
            XCTAssertTrue(r.contains("/\(kind)/"), kind)
            XCTAssertTrue(r.contains("99.mkv"), kind)
        }
    }

    func testRedactsNonHTTPUserinfo() {
        let r = DebugLogger.redactCredentials("rtsp://alice:hunter2@cam.example/stream")
        XCTAssertFalse(r.contains("alice"))
        XCTAssertFalse(r.contains("hunter2"))
    }

    func testLogCriticalRedactsCredentials() throws {
        DebugLogger.shared.logCritical("crash url=http://h.example/alice/sesame/77.ts?token=JWTSECRET marker-gnm3")
        let text = try String(contentsOf: DebugLogger.shared.logFileURL, encoding: .utf8)
        let line = try XCTUnwrap(text.split(separator: "\n").last { $0.contains("marker-gnm3") })
        XCTAssertFalse(line.contains("alice"))
        XCTAssertFalse(line.contains("sesame"))
        XCTAssertFalse(line.contains("JWTSECRET"))
    }

    // MARK: - gnm.3 fix round

    func testRedactionIsLinearOnLongRuns() {
        let base64ish = String(repeating: "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo", count: 2_300) // ~80k
        for input in [String(repeating: "a", count: 50_000), base64ish] {
            let start = Date()
            _ = DebugLogger.redactCredentials(input)
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.5, "\(input.count) chars")
        }
    }

    func testQueryParamsAreCaseInsensitiveAndCoverNewNames() {
        let r = DebugLogger.redactCredentials(
            "https://h/x?USERNAME=alice&Password=sesame&API_KEY=k1&apikey=k2&auth=k3&access_token=k4&X-Plex-Token=k5&T=k6&S=k7")
        for secret in ["alice", "sesame", "k1", "k2", "k3", "k4", "k5", "k6", "k7"] {
            XCTAssertFalse(r.contains(secret), secret)
        }
        XCTAssertTrue(r.contains("https://h/x"))
    }

    func testBarePathRedactsBeforeFragmentAndListDelimiters() {
        for input in ["http://h/alice/sesame/12345.ts#frag",
                      "urls=[http://h/alice/sesame/1,http://h/alice/sesame/2]",
                      "a;http://h/alice/sesame/3;b", "<http://h/alice/sesame/4>"] {
            let r = DebugLogger.redactCredentials(input)
            XCTAssertFalse(r.contains("alice"), input)
            XCTAssertFalse(r.contains("sesame"), input)
        }
    }

    func testPercentEncodedParamsAreRedacted() {
        let r = DebugLogger.redactCredentials("https://h/x%3Fusername%3Dalice%26password%3Dsesame and user%3Dbob%26pass%3Dpw2")
        for secret in ["alice", "sesame", "bob", "pw2"] {
            XCTAssertFalse(r.contains(secret), secret)
        }
    }

    /// Documents accepted over-redaction: any host/a/b/<digits> path is masked.
    func testBarePathOverRedactionIsAccepted() {
        let r = DebugLogger.redactCredentials("https://abs.example/api/items/42")
        XCTAssertEqual(r, "https://abs.example/***/***/42")
    }
}
