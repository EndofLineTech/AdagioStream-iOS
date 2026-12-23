import XCTest
@testable import AdagioStream

/// Truth-table coverage for beads_mobilemusic-uxb.3's shared validation
/// decision function — the pure logic behind AddProviderView, WelcomeSetupView,
/// and AddManualEntryView's inline field captions.
final class ProviderFormValidationTests: XCTestCase {

    // MARK: - validate(kind:name:host:username:password:)

    func testAllFieldsValidReturnsNoErrors() {
        let result = ProviderFormValidation.validate(
            kind: .xtreamCodes,
            name: "My Server",
            host: "https://example.com",
            username: "user",
            password: "pass"
        )
        XCTAssertTrue(result.isValid)
        XCTAssertNil(result.name)
        XCTAssertNil(result.host)
        XCTAssertNil(result.username)
        XCTAssertNil(result.password)
    }

    func testEmptyNameIsRejected() {
        let result = ProviderFormValidation.validate(
            kind: .m3u, name: "", host: "https://example.com/list.m3u", username: "", password: ""
        )
        XCTAssertEqual(result.name, "Name is required")
        XCTAssertFalse(result.isValid)
    }

    func testWhitespaceOnlyNameIsRejected() {
        let result = ProviderFormValidation.validate(
            kind: .m3u, name: "   ", host: "https://example.com/list.m3u", username: "", password: ""
        )
        XCTAssertEqual(result.name, "Name is required")
    }

    func testEmptyHostIsRejected() {
        let result = ProviderFormValidation.validate(kind: .m3u, name: "X", host: "", username: "", password: "")
        XCTAssertEqual(result.host, "Enter a valid URL (http/https)")
    }

    func testNonHTTPSchemeIsRejected() {
        let result = ProviderFormValidation.validate(
            kind: .m3u, name: "X", host: "ftp://example.com/list.m3u", username: "", password: ""
        )
        XCTAssertEqual(result.host, "Enter a valid URL (http/https)")
    }

    func testHTTPSchemeIsAccepted() {
        let result = ProviderFormValidation.validate(
            kind: .m3u, name: "X", host: "http://example.com/list.m3u", username: "", password: ""
        )
        XCTAssertNil(result.host)
    }

    func testM3UDoesNotRequireUsernameOrPassword() {
        let result = ProviderFormValidation.validate(
            kind: .m3u, name: "X", host: "https://example.com/list.m3u", username: "", password: ""
        )
        XCTAssertTrue(result.isValid)
    }

    func testM3UWithGarbageURLIsInvalid() {
        // Deliberately malformed (no scheme at all) — URL(string:) still parses many
        // strings, so this exercises the "no scheme" branch of isValidURL.
        let result = ProviderFormValidation.validate(
            kind: .m3u, name: "X", host: "not a url", username: "", password: ""
        )
        XCTAssertNotNil(result.host)
    }

    func testXtreamCodesRequiresUsernameAndPassword() {
        let result = ProviderFormValidation.validate(
            kind: .xtreamCodes, name: "X", host: "https://example.com", username: "", password: ""
        )
        XCTAssertEqual(result.username, "Username is required")
        XCTAssertEqual(result.password, "Password is required")
        XCTAssertFalse(result.isValid)
    }

    func testSubsonicRequiresUsernameAndPassword() {
        let result = ProviderFormValidation.validate(
            kind: .subsonic, name: "X", host: "https://example.com", username: "u", password: ""
        )
        XCTAssertNil(result.username)
        XCTAssertEqual(result.password, "Password is required")
    }

    func testAudiobookshelfRequiresUsernameAndPassword() {
        let result = ProviderFormValidation.validate(
            kind: .audiobookshelf, name: "X", host: "https://example.com", username: "", password: "p"
        )
        XCTAssertEqual(result.username, "Username is required")
        XCTAssertNil(result.password)
    }

    func testEverythingMissingReportsEveryField() {
        let result = ProviderFormValidation.validate(
            kind: .xtreamCodes, name: "", host: "", username: "", password: ""
        )
        XCTAssertEqual(result.name, "Name is required")
        XCTAssertEqual(result.host, "Enter a valid URL (http/https)")
        XCTAssertEqual(result.username, "Username is required")
        XCTAssertEqual(result.password, "Password is required")
    }

    // MARK: - validateManualEntry(name:url:hasGroup:)

    func testManualEntryAllValidReturnsNoErrors() {
        let result = ProviderFormValidation.validateManualEntry(
            name: "My Stream", url: "https://example.com/stream.m3u8", hasGroup: true
        )
        XCTAssertTrue(result.isValid)
    }

    func testManualEntryEmptyNameIsRejected() {
        let result = ProviderFormValidation.validateManualEntry(name: "", url: "https://x.com/s", hasGroup: true)
        XCTAssertEqual(result.name, "Name is required")
    }

    func testManualEntryEmptyURLIsRejected() {
        let result = ProviderFormValidation.validateManualEntry(name: "X", url: "", hasGroup: true)
        XCTAssertEqual(result.url, "Stream URL is required")
    }

    func testManualEntryDisallowedSchemeIsRejected() {
        let result = ProviderFormValidation.validateManualEntry(name: "X", url: "ftp://x.com/s", hasGroup: true)
        XCTAssertEqual(result.url, "Enter a valid URL (http/https/rtsp/rtmp/mms)")
    }

    func testManualEntryAcceptsRTSPAndRTMPAndMMS() {
        for scheme in ["rtsp", "rtmp", "mms", "http", "https"] {
            let result = ProviderFormValidation.validateManualEntry(
                name: "X", url: "\(scheme)://x.com/s", hasGroup: true
            )
            XCTAssertNil(result.url, "scheme \(scheme) should be accepted")
        }
    }

    func testManualEntryMissingGroupIsRejected() {
        let result = ProviderFormValidation.validateManualEntry(name: "X", url: "https://x.com/s", hasGroup: false)
        XCTAssertEqual(result.group, "Choose a group")
    }

    // MARK: - isValidURL

    func testIsValidURLRejectsEmptyString() {
        XCTAssertFalse(ProviderFormValidation.isValidURL("", allowedSchemes: ["http", "https"]))
    }

    // beads_mobilemusic-gnm.3: shared URLs go through the same stream-scheme allowlist.
    func testSharedURLRejectsNonStreamSchemes() {
        for s in ["ftp://h/x.mp3", "smb://h/share/x.mp3", "file:///etc/passwd", "javascript:alert(1)"] {
            XCTAssertFalse(ProviderFormValidation.isAllowedStreamURL(URL(string: s)!), s)
        }
    }

    func testSharedURLAcceptsStreamSchemes() {
        for s in ["http://h/x", "https://h/x", "HTTPS://h/x", "rtsp://h/x", "rtmp://h/x", "mms://h/x"] {
            XCTAssertTrue(ProviderFormValidation.isAllowedStreamURL(URL(string: s)!), s)
        }
    }

    func testConsumeSharedURLDropsMalformedHeadSoQueueAdvances() {
        let pending = [["url": "http://bad url with spaces"], ["name": "Good", "url": "https://h.example/s.m3u8"]]
        let first = ProviderFormValidation.consumeSharedURL(from: pending)
        XCTAssertNil(first.entry)
        XCTAssertEqual(first.remaining.count, 1)
        let second = ProviderFormValidation.consumeSharedURL(from: first.remaining)
        XCTAssertEqual(second.entry?.name, "Good")
        XCTAssertTrue(second.remaining.isEmpty)
    }

    func testConsumeSharedURLConsumesRejectedSchemeAndMissingURL() {
        for head in [["url": "file:///etc/passwd"], ["url": "javascript:alert(1)"], ["name": "no url"]] {
            let r = ProviderFormValidation.consumeSharedURL(from: [head])
            XCTAssertNil(r.entry)
            XCTAssertTrue(r.remaining.isEmpty)
        }
    }

    // MARK: - beads_mobilemusic-lv2d: a shared address names itself by its host only (Android tkxx parity)

    func testSharedEntryNameIsHostOrFallbackNeverTheAddress() {
        let cases: [(String, String)] = [
            ("http://user:pass@example.com:8080/live/user/pass/1.ts", "example.com"),
            ("https://tv.example.com/s.m3u8?username=user&password=pass", "tv.example.com"),
            ("http://user@pass@example.com/x", "example.com"),
            ("http://example.com/x?u=user@pass", "Shared Stream"),
            ("rtsp:user:pass", "Shared Stream"),
        ]
        for (address, expected) in cases {
            let url = URL(string: address)!
            XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: nil, url: url), expected)
            XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: "  ", url: url), expected)
        }
    }

    func testSharedEntryNameKeepsTypedText() {
        let url = URL(string: "http://user:pass@example.com/1.ts")!
        XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: " Kitchen Radio ", url: url), "Kitchen Radio")
    }

    // The share sheet can hand over the address itself as its text: that's not a name.
    func testSharedEntryNameIgnoresTypedTextHoldingTheAddress() {
        let url = URL(string: "http://example.com/live/1.ts?token=abc123")!
        for typed in [url.absoluteString, "Watch this: \(url.absoluteString)"] {
            XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: typed, url: url), "example.com")
        }
    }

    func testSharedEntryNameIgnoresTypedTextHoldingTheLogin() {
        let url = URL(string: "http://user:p%40ss@example.com/1.ts")!
        for typed in ["user", "my user stream", "p@ss", "p%40ss", "http://user:p%40ss@example.com"] {
            XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: typed, url: url), "example.com", typed)
        }
        XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: "Kitchen Radio", url: url), "Kitchen Radio")
    }

    func testSharedEntryNameIgnoresTypedPathQueryOrAddressShapedText() {
        let url = URL(string: "http://example.com/live/alice/secret/1.ts?username=alice&password=secret")!
        for typed in ["/live/alice/secret/1.ts", "username=alice&password=secret", "x://y", "a@b", "\n\n"] {
            XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: typed, url: url), "example.com", typed)
        }
        XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: "\nKitchen Radio\n", url: url), "Kitchen Radio")
    }

    // An older Share Extension queued the full address as the name.
    func testConsumeSharedURLIgnoresOldQueuedNameThatIsTheAddress() {
        let address = "http://user:pass@example.com/live/user/pass/1.ts"
        XCTAssertEqual(ProviderFormValidation.consumeSharedURL(from: [["url": address, "name": address]]).entry?.name, "example.com")
        let noHost = "rtsp:user:pass"
        XCTAssertEqual(ProviderFormValidation.consumeSharedURL(from: [["url": noHost, "name": noHost]]).entry?.name, "Shared Stream")
    }

    func testConsumeSharedURLNamesByHostWhenNoNameWasTyped() {
        let pending = [["url": "http://user:pass@example.com/live/user/pass/1.ts"], ["url": "rtsp:user:pass"]]
        let first = ProviderFormValidation.consumeSharedURL(from: pending)
        XCTAssertEqual(first.entry?.name, "example.com")
        XCTAssertEqual(first.entry?.url.absoluteString, "http://user:pass@example.com/live/user/pass/1.ts")
        XCTAssertEqual(ProviderFormValidation.consumeSharedURL(from: first.remaining).entry?.name, "Shared Stream")
    }

    // MARK: - beads_mobilemusic-c0m: cleartext http warning (Android isHostCleartextHttp parity)

    func testIsCleartextHTTPDetectsHTTPIgnoringCaseAndWhitespace() {
        for host in ["http://nas.local:4533", "HTTP://nas.local", "  http://192.168.1.10:4533 "] {
            XCTAssertTrue(ProviderFormValidation.isCleartextHTTP(host), host)
        }
    }

    func testIsCleartextHTTPFalseForHTTPSEmptyAndSchemeless() {
        for host in ["https://nas.example.com", "", "nas.local:4533", "httpx://nas"] {
            XCTAssertFalse(ProviderFormValidation.isCleartextHTTP(host), host)
        }
    }

    func testSurroundingWhitespaceInHostIsAcceptedAndTrimmed() {
        let r = ProviderFormValidation.validate(
            kind: .subsonic, name: "n", host: "  http://nas.local:4533 ", username: "u", password: "p"
        )
        XCTAssertNil(r.host)
        XCTAssertEqual(ProviderFormValidation.trimmedURL("  http://nas.local:4533 ")?.absoluteString, "http://nas.local:4533")
    }

    func testIsCleartextHTTPIgnoresWhitespaceForXtreamStyleHostWithPort() {
        XCTAssertTrue(ProviderFormValidation.isCleartextHTTP(" http://xtream.example:8080"))
        XCTAssertTrue(ProviderFormValidation.isCleartextHTTP("\nHTTP://xtream.example:8080 "))
    }

    func testTrimmedURLIsNilForEmptyAndWhitespaceOnly() {
        XCTAssertNil(ProviderFormValidation.trimmedURL(""))
        XCTAssertNil(ProviderFormValidation.trimmedURL("   "))
    }

    func testCleartextWarningDoesNotClaimTokenAuthIsSafe() {
        let w = ProviderFormValidation.cleartextHTTPWarning
        XCTAssertFalse(w.localizedCaseInsensitiveContains("safe"))
        XCTAssertTrue(w.contains("credentials"))
        XCTAssertTrue(w.contains("https"))
    }

    // MARK: - beads_mobilemusic-x1mr: Foundation reads http://bob:12/ss@h.example/x as host "bob", port 12

    func testSharedEntryNameNeverSuggestsTheUserNameFoundationReadsAsHost() {
        for (address, password) in [("http://bob:12/ss@h.example/x", "12/ss"), ("http://bob:12/ss@h.example", "12/ss"),
                                    ("http://bob:12?ss@h.example/x", "12?ss")] {
            let url = URL(string: address)!
            for typed in [nil, "bob", password, "bob:\(password)"] as [String?] {
                XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: typed, url: url), "Shared Stream",
                               "\(typed ?? "nil") \(address)")
            }
        }
    }

    /// Ordinary addresses: the same suggested and kept names as before x1mr.
    func testSharedEntryNameOfOrdinaryAddressesIsUnchanged() {
        let cases: [(String, String)] = [
            ("http://example.com/live/1.ts", "example.com"),
            ("http://alice:secret@example.com/1.ts", "example.com"),
            ("http://example.com/x?u=alice@example.org", "Shared Stream"),
            ("http://example.com:8080/x", "example.com"),
            ("http://[2001:db8::1]:8080/x", "[2001:db8::1]"),
            ("http://example.com:8080/live/alice/secret/1.ts", "example.com"),
        ]
        for (address, host) in cases {
            let url = URL(string: address)!
            XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: nil, url: url), host, address)
            XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: "Kitchen Radio", url: url), "Kitchen Radio", address)
            XCTAssertEqual(ProviderFormValidation.sharedEntryName(typed: "example.com", url: url), "example.com", address)
        }
    }
}
