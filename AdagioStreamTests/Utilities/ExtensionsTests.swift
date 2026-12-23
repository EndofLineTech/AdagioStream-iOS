import XCTest
@testable import AdagioStream

final class ExtensionsTests: XCTestCase {

    // MARK: - String.extractAttribute

    func testExtractAttributeFindsQuotedValue() {
        let line = #"#EXTINF:-1 tvg-id="channel1" tvg-name="My Channel" group-title="News",Display Name"#
        XCTAssertEqual(line.extractAttribute("tvg-id"), "channel1")
        XCTAssertEqual(line.extractAttribute("tvg-name"), "My Channel")
        XCTAssertEqual(line.extractAttribute("group-title"), "News")
    }

    func testExtractAttributeReturnsNilForMissingKey() {
        let line = #"#EXTINF:-1 tvg-id="channel1",Channel"#
        XCTAssertNil(line.extractAttribute("tvg-name"))
        XCTAssertNil(line.extractAttribute("tvg-logo"))
    }

    func testExtractAttributeHandlesEmptyValue() {
        let line = #"#EXTINF:-1 tvg-id="" tvg-name="Test",Channel"#
        // Empty quoted values are treated as missing (nil)
        XCTAssertNil(line.extractAttribute("tvg-id"))
    }

    // MARK: - URL.xtreamCodesURL

    func testXtreamCodesURLWithAction() {
        let base = URL(string: "http://example.com")!
        let url = base.xtreamCodesURL(username: "user", password: "pass", action: "get_live_streams")

        XCTAssertNotNil(url)
        let components = URLComponents(url: url!, resolvingAgainstBaseURL: false)!
        XCTAssertEqual(components.path, "/player_api.php")

        let queryDict = Dictionary(uniqueKeysWithValues: components.queryItems!.map { ($0.name, $0.value!) })
        XCTAssertEqual(queryDict["username"], "user")
        XCTAssertEqual(queryDict["password"], "pass")
        XCTAssertEqual(queryDict["action"], "get_live_streams")
    }

    func testXtreamCodesURLOmitsActionWhenEmpty() {
        let base = URL(string: "http://example.com")!
        let url = base.xtreamCodesURL(username: "user", password: "pass", action: "")

        XCTAssertNotNil(url)
        let components = URLComponents(url: url!, resolvingAgainstBaseURL: false)!
        let queryNames = components.queryItems!.map(\.name)
        XCTAssertFalse(queryNames.contains("action"))
    }

    func testXtreamCodesURLWithExtraParams() {
        let base = URL(string: "http://example.com")!
        let url = base.xtreamCodesURL(
            username: "user",
            password: "pass",
            action: "get_live_streams",
            params: ["category_id": "5"]
        )

        XCTAssertNotNil(url)
        let components = URLComponents(url: url!, resolvingAgainstBaseURL: false)!
        let queryDict = Dictionary(uniqueKeysWithValues: components.queryItems!.map { ($0.name, $0.value!) })
        XCTAssertEqual(queryDict["category_id"], "5")
    }

    // MARK: - Int.durationString

    func testDurationStringZero() {
        XCTAssertEqual(0.durationString, "0:00")
    }

    func testDurationStringUnderAnHour() {
        XCTAssertEqual(90.durationString, "1:30")
    }

    func testDurationStringRollsOverAtAnHour() {
        // beads_mobilemusic-t96.2: the buggy SwiftUI copies rendered "125:30"
        // for a track over an hour instead of rolling to h:mm:ss.
        XCTAssertEqual(7530.durationString, "2:05:30")
        XCTAssertEqual(3600.durationString, "1:00:00")
    }

    // MARK: - URL.redactedForLog

    func testRedactedForLogKeepsSchemeHostPortAndExtensionOnly() throws {
        for (address, expected) in [
            ("http://example.com/live/alice/sesame/123.ts", "http://example.com (.ts)"),
            ("http://h.example:8080/alice/sesame/123.ts", "http://h.example:8080 (.ts)"),
            ("https://bob:hunter2@h.example/x.mp3", "https://h.example (.mp3)"),
            ("http://example.com/player_api.php?username=alice&password=sesame", "http://example.com (.php)"),
            ("http://navidrome.example.com/rest/ping.view?u=alice&p=sesame&v=1.16.1", "http://navidrome.example.com"),
            ("https://abs.example.com/audiobookshelf/s/item/abc/track.m4b?token=eyJh.sig&width=400", "https://abs.example.com (.m4b)"),
        ] {
            XCTAssertEqual(try XCTUnwrap(URL(string: address)).redactedForLog, expected)
        }
    }

    // MARK: - URL.displayHost (beads_mobilemusic-ihg0, matches Android UrlSanitizer.host)

    /// On screen a stream address shows only its host, as written: never the scheme, port,
    /// path, query, user name or password (Xtream and many M3U addresses carry the login).
    func testDisplayHostShowsOnlyTheHost() throws {
        for (address, expected) in [
            ("http://tv.example.com:8080/live/alice/s3cret/12345.ts", "tv.example.com"),
            ("http://tv.example.com:8080/get.php?username=alice&password=s3cret&type=m3u_plus", "tv.example.com"),
            ("https://alice:s3cret@iptv.example.com/playlist.m3u8", "iptv.example.com"),
            ("http://alice@iptv.example.com/x.ts", "iptv.example.com"),
            ("http://192.168.1.20:8000/stream?token=s3cret#frag", "192.168.1.20"),
            ("rtsp://radio.example.org", "radio.example.org"),
            ("http://[2001:db8::1]:8080/x", "[2001:db8::1]"),
            ("http://TV.Example.com/x", "TV.Example.com"),
        ] {
            XCTAssertEqual(try XCTUnwrap(URL(string: address)).displayHost, expected, address)
        }
    }

    /// No host, or an `@` after the host (unclear where a password ends): no line at all.
    func testDisplayHostIsNilWithoutAClearHost() throws {
        for address in [
            "tv.example.com/live/alice/s3cret/1.ts",
            "alice:s3cret@tv.example.com/1.ts",
            "file:///var/mobile/a.mp3",
            "http://",
            "http:///live/alice/s3cret/1.ts",
            "http://alice:s3cret@",
            "http://tv.example.com/live/alice@x/1.ts",
            "http://tv.example.com/get.php?username=alice&password=s3@cret",
        ] {
            XCTAssertNil(try XCTUnwrap(URL(string: address)).displayHost, address)
        }
    }

    /// An unencoded / ? # or \ in a password makes its first part look like the host; the "@" after it gives it away.
    /// Each case fails if the "@ after the host" check is removed (same cases as Android, q0vo review).
    func testDisplayHostIsNilWhenAnAtSignFollowsTheHost() throws {
        for address in [
            "http://alice:1234/x@h/",
            "http://alice:12?x@h",
            "http://alice:1#x@h",
            "http://alice:1\\x@h",
            "http://token/x@h",
        ] {
            XCTAssertNil(try XCTUnwrap(URL(string: address)).displayHost, address)
        }
    }

    /// An "@" before the host, or an encoded one, is part of the login: the host still shows.
    func testDisplayHostShowsTheHostAfterAnAtSignInTheLogin() throws {
        XCTAssertEqual(try XCTUnwrap(URL(string: "http://user@pass@host/x")).displayHost, "host")
        XCTAssertEqual(try XCTUnwrap(URL(string: "http://alice:p%40ss@host")).displayHost, "host")
    }
}
