import XCTest
@testable import AdagioStream

/// beads_mobilemusic-7iq: matches Android's
/// `https://music.youtube.com/search?q=${Uri.encode(query)}`.
final class YouTubeMusicSearchURLTests: XCTestCase {

    func testBuildsYouTubeMusicSearchURL() {
        XCTAssertEqual(
            SavedSongRowView.youTubeMusicSearchURL(for: "Hey Jude The Beatles")?.absoluteString,
            "https://music.youtube.com/search?q=Hey%20Jude%20The%20Beatles"
        )
    }

    func testEncodesQueryDelimiters() {
        // `&`, `+`, `=` and `#` must not split or truncate the q parameter.
        XCTAssertEqual(
            SavedSongRowView.youTubeMusicSearchURL(for: "Simon & Garfunkel +=#")?.absoluteString,
            "https://music.youtube.com/search?q=Simon%20%26%20Garfunkel%20%2B%3D%23"
        )
    }
}
