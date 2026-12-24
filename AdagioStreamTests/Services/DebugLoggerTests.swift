import XCTest
@testable import AdagioStream

final class DebugLoggerTests: XCTestCase {
    func testRedactsXCStreamURL() {
        let input = #"play() channel="CNN" url=https://tv.example.com:8080/live/myuser/mypass/12345.ts"#
        let result = DebugLogger.redactCredentials(input)
        XCTAssertTrue(result.hasSuffix("url=https://tv.example.com:8080"))
        XCTAssertFalse(result.contains("myuser"))
        XCTAssertFalse(result.contains("mypass"))
    }

    func testRedactsXCApiURL() {
        let input = "fetching https://tv.example.com/player_api.php?username=admin&password=secret&action=get_live"
        let result = DebugLogger.redactCredentials(input)
        XCTAssertFalse(result.contains("admin"))
        XCTAssertFalse(result.contains("secret"))
        XCTAssertEqual(result, "fetching https://tv.example.com (.php)")
    }

    func testDoesNotRedactNonXCURLs() {
        let input = "fetching https://cdn.example.com/images/logo.png"
        let result = DebugLogger.redactCredentials(input)
        XCTAssertEqual(result, "fetching https://cdn.example.com (.png)")
    }

    // Review #3: a URL with userinfo (https://user:pass@host) must not leak the
    // credentials into the log (ABS discovery logs the typed host on failure).
    func testRedactsURLUserinfo() {
        let input = "ABS discovery failed for https://alice:hunter2@abs.example.com/status: timeout"
        let result = DebugLogger.redactCredentials(input)
        XCTAssertFalse(result.contains("alice"))
        XCTAssertFalse(result.contains("hunter2"))
        XCTAssertTrue(result.contains("abs.example.com"))
    }

    func testRedactsSubsonicQueryParams() {
        // Subsonic API URL with token auth: u= username, t= token, s= salt
        let tokenInput = "/rest/stream?u=alice&t=abc123&s=saltydog&id=42&v=1.16.1&c=AdagioStream"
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
        let legacyInput = "/rest/ping?u=bob&p=enc:68656c6c6f&v=1.16.1&c=AdagioStream"
        let legacyResult = DebugLogger.redactCredentials(legacyInput)
        XCTAssertFalse(legacyResult.contains("bob"), "u= must be redacted")
        XCTAssertFalse(legacyResult.contains("68656c6c6f"), "p= (legacy password) must be redacted")
        XCTAssertTrue(legacyResult.contains("v=1.16.1"))
        XCTAssertTrue(legacyResult.contains("c=AdagioStream"))
    }

    func testRedactsABSTokenParam() {
        // ymf.3: ABS stream/cover URLs carry a live JWT in ?token=.
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1In0.sig"
        let input = "Media parsed: url=/audiobookshelf/s/item/abc/track.m4b?token=\(jwt)&width=400"
        let result = DebugLogger.redactCredentials(input)
        XCTAssertFalse(result.contains(jwt), "token= (ABS access token) must be redacted")
        XCTAssertTrue(result.contains("token=***"))
        XCTAssertTrue(result.contains("width=400"), "non-credential params must survive")

        // token= mid-query (after another param) must also be redacted.
        let mid = "url=/audiobookshelf/api/items/abc/cover?width=400&token=\(jwt)"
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
        let docs = StorageLocation.documents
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
        let noExt = DebugLogger.redactCredentials("http://tv.example.com/alice/sesame/12345")
        XCTAssertFalse(noExt.contains("alice"))
        XCTAssertFalse(noExt.contains("sesame"))
    }

    func testRedactsXtreamMovieAndSeriesPathCredentials() {
        for kind in ["movie", "series"] {
            let r = DebugLogger.redactCredentials("http://tv.example.com:8080/\(kind)/alice/sesame/99.mkv")
            XCTAssertFalse(r.contains("alice"), kind)
            XCTAssertFalse(r.contains("sesame"), kind)
            XCTAssertTrue(r.contains("tv.example.com:8080"), kind)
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

    /// ktcb: older builds named some streams with their full address, login included. The SXM matcher logs
    /// channel names (and their stripped and lowercased forms); none of those lines may carry the login.
    func testSXMMatcherLogLinesHideLoginsInAddressShapedChannelNames() throws {
        let logger = DebugLogger.shared
        let wasEnabled = logger.isEnabled
        logger.clearLogs()
        logger.isEnabled = true
        defer {
            logger.clearLogs()
            logger.isEnabled = wasEnabled
        }
        let names = [
            "Radio: http://ktcbuser:ktcbpass@iptv.example.com:8080/live/ktcbuser/ktcbpass/101.ts",
            "http://iptv.example.com/get.php?username=ktcbuser&password=ktcbpass&type=m3u_plus",
            "http://iptv.example.com:8080/ktcbuser/ktcbpass/102",
            "HTTP://KTCBUSER:KTCBPASS@IPTV.EXAMPLE.COM/stream",
        ]
        let channels = names.enumerated().map { index, name in
            Channel(id: "ktcb\(index)", name: name, streamURL: URL(string: "http://example.com/\(index)")!, group: "SiriusXM")
        }
        _ = SXMMetadataService.buildDeeplinkMap(
            appChannels: channels, stations: [(name: "90s on 9", identifier: "8206")], sortPrefixes: ["Radio: "])
        _ = logger.isEnabled // waits for the log's queue

        let text = try String(contentsOf: logger.logFileURL, encoding: .utf8)
        let lines = text.split(separator: "\n").filter { $0.contains("[SXM]") }
        XCTAssertTrue(lines.contains { $0.contains("stripped") }, "the prefix-strip line was logged")
        XCTAssertTrue(lines.contains { $0.contains("Unmatched channels:") }, "the unmatched list was logged")
        XCTAssertTrue(lines.contains { $0.contains("iptv.example.com") }, "the host is kept for debugging")
        for line in lines {
            XCTAssertFalse(line.lowercased().contains("ktcbuser"), "login in log line: \(line)")
            XCTAssertFalse(line.lowercased().contains("ktcbpass"), "password in log line: \(line)")
        }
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
        XCTAssertTrue(r.contains("https://h"))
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

    /// Documents accepted over-redaction: any a/b/<digits> path is masked.
    func testBarePathOverRedactionIsAccepted() {
        let r = DebugLogger.redactCredentials("GET /api/items/42")
        XCTAssertEqual(r, "GET /***")
    }

    // MARK: - Backups (beads_mobilemusic-1l6h)

    private func isExcludedFromBackup(_ url: URL) throws -> Bool {
        var url = url
        url.removeAllCachedResourceValues()
        return try XCTUnwrap(url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup)
    }

    /// Empties the log and leaves an empty log and an old -prev file, as the crash reporter and older versions did.
    private func startWithFilesMadeElsewhere() -> (log: URL, previous: URL) {
        let logger = DebugLogger.shared
        logger.clearLogs()
        _ = logger.isEnabled // waits for the log's queue
        let log = logger.logFileURL
        let previous = log.deletingLastPathComponent().appendingPathComponent("adagiostream-debug-prev.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        FileManager.default.createFile(atPath: previous.path, contents: Data("old\n".utf8))
        return (log, previous)
    }

    func testALogFileMadeElsewhereIsLeftOutOfBackupsAndGetsAHeader() throws {
        let (log, previous) = startWithFilesMadeElsewhere()
        defer { DebugLogger.shared.clearLogs() }
        XCTAssertFalse(try isExcludedFromBackup(log))

        DebugLogger.shared.logCritical("marker-backup")

        XCTAssertTrue(try isExcludedFromBackup(log))
        XCTAssertTrue(try isExcludedFromBackup(previous))
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("=== AdagioStream Debug Log ==="), text)
        XCTAssertTrue(text.contains("marker-backup"))
    }

    /// The crash reporter opens the log first, at launch.
    func testTheCrashReportersLogFileIsLeftOutOfBackupsAndGetsAHeader() throws {
        let (log, previous) = startWithFilesMadeElsewhere()
        try FileManager.default.removeItem(at: log)
        defer { DebugLogger.shared.clearLogs() }

        let descriptor = DebugLogger.shared.openDescriptorForAppending()
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        close(descriptor)

        XCTAssertTrue(try isExcludedFromBackup(log))
        XCTAssertTrue(try isExcludedFromBackup(previous))
        XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).hasPrefix("=== AdagioStream Debug Log ==="))
    }
}
