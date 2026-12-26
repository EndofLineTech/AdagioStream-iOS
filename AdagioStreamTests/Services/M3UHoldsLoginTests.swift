@testable import AdagioStream
import XCTest

/// beads_mobilemusic-ytm3 (parity-ycn, Android beads_adagio-ey0z): a shared M3U with a login on any line, logo
/// included, asks before sharing. Same cases as Android's M3UHoldsLoginTest.
final class M3UHoldsLoginTests: XCTestCase {
    private func file(_ extinf: String, _ url: String = "https://radio.example/stream.mp3") -> String {
        "#EXTM3U\n\(extinf)\n\(url)\n"
    }

    private func playlist(stream: String, logo: String? = nil) -> CustomPlaylist {
        let entry = CustomPlaylistEntry(name: "Station", streamURL: URL(string: stream)!, logoURL: logo.flatMap(URL.init(string:)))
        return CustomPlaylist(name: "Mine", groups: [CustomPlaylistGroup(name: "Radio", entries: [entry])])
    }

    func testStreamLogin() {
        XCTAssertTrue(M3UExporter.holdsLogin(M3UExporter.export(playlist(stream: "http://bob:s3cret@iptv.example/live/1.ts"))))
        XCTAssertTrue(M3UExporter.holdsLogin(M3UExporter.export(playlist(stream: "http://iptv.example:8080/live/bob/s3cret/123.ts"))))
        XCTAssertTrue(M3UExporter.holdsLogin(M3UExporter.export(playlist(stream: "http://iptv.example/get.php?username=bob&password=s3cret"))))
    }

    func testLogoLogin() {
        XCTAssertTrue(M3UExporter.holdsLogin(M3UExporter.export(
            playlist(stream: "https://radio.example/stream.mp3", logo: "https://cdn.example/logo.png?token=abc123"))))
        XCTAssertTrue(M3UExporter.holdsLogin(file(#"#EXTINF:-1 tvg-logo="https://cdn.example/logo.png?token=abc123" group-title="Radio",Jazz"#)))
        XCTAssertTrue(M3UExporter.holdsLogin(file(#"#EXTINF:-1 tvg-logo="http://bob:s3cret@cdn.example/logo.png" group-title="Radio",Jazz"#)))
    }

    func testEncodedLogin() {
        XCTAssertTrue(M3UExporter.holdsLogin(file(#"#EXTINF:-1 group-title="Radio",Jazz"#, "http://bob%3As3cret%40iptv.example/live/1.ts")))
        XCTAssertTrue(M3UExporter.holdsLogin(file(#"#EXTINF:-1 group-title="Radio",Jazz"#,
                                                  "https://radio.example/play?u=http%3A%2F%2Fbob%3As3cret%40iptv.example%2Fx")))
    }

    func testSubsonicQuery() {
        XCTAssertTrue(M3UExporter.holdsLogin(file(#"#EXTINF:-1 group-title="Music",Song"#,
                                                  "https://music.example/rest/stream?id=1&u=bob&t=abc123&s=salt")))
    }

    func testNoLogin() {
        XCTAssertFalse(M3UExporter.holdsLogin(file(#"#EXTINF:-1 tvg-logo="https://cdn.example/logo.png" group-title="Jazz & Blues",Smooth Jazz 24/7"#)))
        XCTAssertFalse(M3UExporter.holdsLogin(M3UExporter.export(
            playlist(stream: "https://radio.example/stream.mp3", logo: "https://cdn.example/logo.png"))))
    }

    /// Ordinary radio and image addresses: Android's bare path skips the host and needs two folders before the number,
    /// and its Xtream path needs `/<kind>/<a>/<b>`.
    func testOrdinaryPaths_noLogin() {
        for address in ["https://ice.example/stream/128", "http://host:8000/radio/1.mp3",
                        "https://picsum.photos/200/300", "https://cdn.example/live/stream.mp3",
                        "https://cdn.example/logo@2x.png"] {
            XCTAssertFalse(M3UExporter.holdsLogin(M3UExporter.export(playlist(stream: address))), address)
            XCTAssertFalse(M3UExporter.holdsLogin(M3UExporter.export(
                playlist(stream: "https://radio.example/stream.mp3", logo: address))), address)
        }
    }

    /// Where Android finds a login in a path, so does this.
    func testLoginPaths() {
        for address in ["http://iptv.example/bob/s3cret/123.ts", "http://iptv.example:8080/movie/bob/s3cret",
                        "http://iptv.example/timeshift/bob/s3cret/60/2024-01-01:10-00/123.ts"] {
            XCTAssertTrue(M3UExporter.holdsLogin(M3UExporter.export(playlist(stream: address))), address)
        }
    }

    /// Android's short login names (mac, sid, session, hash, st) count after any symbol, not only after `?&;`.
    func testShortLoginNameAfterSymbol() {
        for query in ["x_sid=abc123", "my.session=abc123", "dev-mac=00:11:22", "a_hash=abc123", "x_st=abc123"] {
            XCTAssertTrue(M3UExporter.holdsLogin(M3UExporter.export(
                playlist(stream: "https://radio.example/stream.mp3?id=1&\(query)"))), query)
        }
        XCTAssertFalse(M3UExporter.holdsLogin(M3UExporter.export(playlist(stream: "https://radio.example/s.mp3?xsid=1&cast=2"))))
    }

    /// Android's "once": one warning per tap on Share, with nothing remembered, so the next share of a file with a
    /// login warns again. The check stores nothing and gives the same answer every time.
    func testWarnsOnEveryShare_nothingRemembered() {
        let before = Set(UserDefaults.standard.dictionaryRepresentation().keys)
        let m3u = M3UExporter.export(playlist(stream: "http://bob:s3cret@iptv.example/live/1.ts"))
        XCTAssertTrue(M3UExporter.holdsLogin(m3u))
        XCTAssertTrue(M3UExporter.holdsLogin(m3u))
        XCTAssertEqual(Set(UserDefaults.standard.dictionaryRepresentation().keys), before)
    }

    func testShareLoginsCopyMatchesAndroid() {
        XCTAssertEqual(M3UExporter.shareLoginsTitle, "Share with Logins?")
        XCTAssertEqual(M3UExporter.shareLoginsMessage,
                       "This file includes your login for these streams. Only share it with people you trust.")
    }
}
